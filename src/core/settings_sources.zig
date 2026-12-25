//! settings.json multi-source loader and precedence chain.
//!
//! This is a deep, single-purpose module: pure source resolution plus a
//! bounded JSON read, with no business logic. It mirrors the reference
//! `utils/settings/constants.ts` (SETTING_SOURCES / PERMISSION_RULE_SOURCES)
//! so that downstream subsystems (permissions, hooks, model governance)
//! all read settings.json from the same five disk sources in the same
//! precedence order.
//!
//! zcode keeps its TOML config stack as the source of truth for
//! zcode-native keys. This module ADDS a parallel settings.json layer so
//! Claude Code config artifacts (.claude/settings.json permissions/hooks/env,
//! availableModels) are honored. TOML and settings.json coexist.
//!
//! Reference: SETTING_SOURCES lists user, project, local, flag, policy for
//! *override* semantics (later wins on scalar merges). PERMISSION_RULE_SOURCES
//! appends cliArg/command/session and is used for *rule collection* (deny
//! beats allow at match time, not by list order). These are kept as two
//! separate enums to match the reference exactly.

const std = @import("std");
const rt = @import("zcode_runtime");
const paths = @import("paths.zig");
const parse_helpers = @import("parse_helpers.zig");
const std_io = @import("std_io.zig");

/// Cap on a single settings.json file. 256 KiB matches the cap used for
/// hook settings.json reads in `core/hooks.zig`. readFileAlloc(.limited(N))
/// yields error.StreamTooLong (NOT error.FileTooBig) when exceeded - we
/// treat that as "too big, ignore" rather than failing the whole load.
const MAX_SETTINGS_BYTES: usize = 256 * 1024;

/// The five disk-backed settings sources, in scalar-override precedence
/// order semantics. See `sourceOrder()` for the override ordering.
pub const Source = enum {
    policy,
    flag,
    user,
    project,
    local,

    /// Lowercase human-readable name matching the reference
    /// `getSettingSourceDisplayNameLowercase` (constants.ts:69-90).
    pub fn displayName(self: Source) []const u8 {
        return switch (self) {
            .policy => "enterprise managed settings",
            .flag => "command line arguments",
            .user => "user settings",
            .project => "shared project settings",
            .local => "project local settings",
        };
    }
};

/// The permission-rule collection sources. Extends `Source` with the
/// runtime-populated cli_arg/command/session sources. Used for *rule
/// collection*, not scalar override. Mirrors PERMISSION_RULE_SOURCES
/// (permissions.ts:109-114). Only the first five are disk-backed; the
/// last three are populated at runtime by later phases (CLI flags, slash
/// commands, in-session approvals).
pub const PermissionRuleSource = enum {
    policy,
    flag,
    user,
    project,
    local,
    cli_arg,
    command,
    session,

    pub fn displayName(self: PermissionRuleSource) []const u8 {
        return switch (self) {
            .policy => "enterprise managed settings",
            .flag => "command line arguments",
            .user => "user settings",
            .project => "shared project settings",
            .local => "project local settings",
            .cli_arg => "CLI argument",
            .command => "command configuration",
            .session => "session",
        };
    }
};

/// Scalar-override order: later sources override earlier ones. Matches the
/// reference SETTING_SOURCES = [user, project, local, flag, policy]
/// (constants.ts:5-22). When merging a scalar, walk this list front to
/// back and let the last source that defines the key win - so policy wins
/// over everything, then flag, then local, project, user.
pub fn sourceOrder() [5]Source {
    return .{ .user, .project, .local, .flag, .policy };
}

/// The process-wide `--settings` value, installed once from the parsed CLI
/// options. Either a path to a settings.json or an inline JSON object -- the
/// reference's `--settings <file-or-json>`, and what zcode's own `--help`
/// already advertised.
///
/// It is a module-level value rather than a parameter because the `flag` scope
/// is one of the five entries in `sourceOrder()` and EVERY consumer of that
/// order (the config bridge, the permission-rule collector, hooks, MCP policy,
/// the status line, plugin settings) walks it with `flag_path = null`. So the
/// level the docs put second-highest in the precedence stack -- above local,
/// project and user -- contributed nothing anywhere: `--settings
/// '{"env":{"X":"1"}}'` was parsed, validated for control characters, stored on
/// `CliOptions.settings_path` and then read by no one. Installing it here fixes
/// every one of those call sites at once instead of threading a new argument
/// through each.
///
/// Owned with `rt.gpa` (process-lifetime) so a caller may free its own copy.
var flag_source: ?[]u8 = null;

/// Install (or clear) the process-wide `--settings` value. Idempotent; the
/// previous value is freed. Call once, before any settings read.
pub fn installFlagSource(value: ?[]const u8) void {
    if (flag_source) |old| {
        rt.gpa.free(old);
        flag_source = null;
    }
    const raw = value orelse return;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return;
    flag_source = rt.gpa.dupe(u8, trimmed) catch null;
}

/// The installed `--settings` value, or null when the flag was absent.
pub fn installedFlagSource() ?[]const u8 {
    return flag_source;
}

/// Which of the three file scopes `--setting-sources` enabled.
///
/// `--setting-sources user,project,local` is "a comma-separated list of
/// setting sources to load". `load()` applied it to zcode's own TOML layers
/// only, so a scope the operator excluded still contributed its
/// settings.json -- its `env` block, its permission rules, its hooks. The
/// managed (policy) and command-line (flag) levels are always on, matching
/// the reference's `getEnabledSettingSources`.
///
/// Not installed (the default) means all three are enabled, so a caller that
/// never installs anything behaves exactly as before.
pub const EnabledSources = struct {
    user: bool = true,
    project: bool = true,
    local: bool = true,
};

var enabled_sources: EnabledSources = .{};

/// Install (or reset) the `--setting-sources` selection. Passing null restores
/// the default, which is "every scope".
pub fn installEnabledSources(selection: ?EnabledSources) void {
    enabled_sources = selection orelse .{};
}

/// The selection to install, given the two switches that narrow it.
///
/// Two flags reach the same decision and they have to be resolved in one
/// place or they disagree:
///
///   - `--setting-sources user,project,local` names the file scopes to load.
///   - `--restricted` "loads only [managed settings] and `--settings`"
///     (cli-reference), which is the same statement with all three file
///     scopes off. `sourceEnabled` hard-codes `.policy` and `.flag` to true,
///     so "all three off" IS that sentence -- there is no second mechanism to
///     keep in step, and the `--settings` a launcher passes keeps working.
///
/// `--restricted` wins, and it wins by SUBTRACTION: it can only ever remove
/// scopes, never restore one, so `--restricted --setting-sources user` does
/// not re-open the user scope. That direction is deliberate -- restricted
/// mode exists so an evaluation harness can trust the sandbox it launched,
/// and a flag combination it did not think about must narrow the sandbox
/// rather than widen it.
///
/// A removed scope is removed WHOLE: its `permissions.deny` goes with its
/// `permissions.allow`, and its hooks go with both. That looks fail-open in the
/// deny dimension and has been filed as such; it is the documented sentence and
/// the reference's behaviour, and `permission_rules.loadSourceRules` records
/// the black-box calibration. Every consumer therefore reads through
/// `readSource`, and the single exception
/// (`readSourceIgnoringSelection`/`workspaceTrust`) is justified on its own
/// docstring rather than by a general "safety pins survive" rule.
pub fn selectionFor(restricted: bool, flag_selection: ?EnabledSources) ?EnabledSources {
    if (restricted) return .{ .user = false, .project = false, .local = false };
    return flag_selection;
}

/// Is this scope enabled for this session? Policy and flag always are.
pub fn sourceEnabled(source: Source) bool {
    return switch (source) {
        .policy, .flag => true,
        .user => enabled_sources.user,
        .project => enabled_sources.project,
        .local => enabled_sources.local,
    };
}

/// True when a `--settings` value is inline JSON rather than a path. A leading
/// `{` is the discriminator, matching `--mcp-config`'s existing rule in
/// `cli/args.zig`.
fn looksLikeInlineJson(value: []const u8) bool {
    return value.len > 0 and value[0] == '{';
}

/// Resolve the effective `--settings` value for a read: the explicit argument
/// when a caller supplied one, otherwise the process-wide installed value.
fn effectiveFlagValue(flag_path: ?[]const u8) ?[]const u8 {
    if (flag_path) |p| {
        const trimmed = std.mem.trim(u8, p, " \t\r\n");
        if (trimmed.len > 0) return trimmed;
    }
    return flag_source;
}

/// Resolve the on-disk file path for one settings source. Caller owns the
/// returned slice. Returns null for the `flag` source when no `--settings`
/// path was supplied (the source is then empty).
///
/// - user    -> {zcode_home}/settings.json (also `~/.claude/settings.json`,
///              see `readSource`/`readUserSource`; this returns only the
///              zcode-native half, for display/provenance purposes)
/// - project -> {cwd}/.claude/settings.json
/// - local   -> {cwd}/.claude/settings.local.json
/// - policy  -> {zcode_home}/policy/settings.json (also the reference's
///              OS-standard managed-settings.json when the platform has
///              one, see `readSource`/`readPolicySource` -- config-layout-
///              missed-149; this returns only the zcode-native half)
/// - flag    -> the explicit --settings path (or null when unset)
pub fn sourcePath(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    source: Source,
    flag_path: ?[]const u8,
) !?[]u8 {
    switch (source) {
        .flag => {
            const value = effectiveFlagValue(flag_path) orelse return null;
            // Inline JSON has no path to report; callers that print a
            // provenance path fall back to the source's display name.
            if (looksLikeInlineJson(value)) return null;
            return try allocator.dupe(u8, value);
        },
        .user => {
            var resolved = try paths.resolve(allocator);
            defer resolved.deinit(allocator);
            return try std.fs.path.join(allocator, &.{ resolved.zcode_home, "settings.json" });
        },
        .policy => {
            var resolved = try paths.resolve(allocator);
            defer resolved.deinit(allocator);
            return try std.fs.path.join(allocator, &.{ resolved.zcode_home, "policy", "settings.json" });
        },
        .project => {
            return try std.fs.path.join(allocator, &.{ cwd, ".claude", "settings.json" });
        },
        .local => {
            return try std.fs.path.join(allocator, &.{ cwd, ".claude", "settings.local.json" });
        },
    }
}

/// Read and parse one settings source. Returns:
/// - null when the source has no file (missing file, or flag source with
///   no --settings path). A missing file is NOT an error.
/// - a Parsed(std.json.Value) wrapping the parsed JSON object otherwise.
///   An empty/whitespace-only file parses to an empty object.
///
/// The caller owns the returned Parsed and must call `.deinit()` on it.
/// Hostile payloads are bounded via parse_helpers.parseJsonBounded.
///
/// A file that is present but unusable (oversize, unreadable, or invalid
/// JSON) degrades to null with a warning for the user/project/local scopes,
/// and is a `SettingsReadError` for the authoritative `policy` and
/// operator-supplied `flag` scopes.
pub fn readSource(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    source: Source,
    flag_path: ?[]const u8,
) !?std.json.Parsed(std.json.Value) {
    // A scope `--setting-sources` left out contributes nothing, whatever the
    // caller is reading it for -- the env block, permission rules, hooks, MCP
    // policy. Gating here rather than at each consumer is what makes the flag
    // mean the same thing everywhere.
    if (!sourceEnabled(source)) return null;
    return readSourceIgnoringSelection(allocator, cwd, source, flag_path);
}

/// `readSource` without the `--setting-sources` gate.
///
/// For the one class of key that the source selection must not be able to
/// drop: a SAFETY PIN, i.e. a setting whose whole point is to withhold
/// authority. The selection says which sources *configure* the session;
/// silently discarding an operator's `"workspaceTrust": "never"` because they
/// also passed `--setting-sources project` would fail open in exactly the
/// direction that executes repository-supplied commands.
///
/// `workspaceTrust` is the only member of that class, and the reason it is one
/// is narrower than "the key restricts": the selection ITSELF is a documented
/// trust signal, since `--setting-sources user` is one of the listed ways to
/// run an untrusted repository. Reading the key past the gate is what lets the
/// flag turn the default grant off, rather than a case of one scope's opinion
/// outliving the scope.
///
/// Every other caller wants `readSource`, INCLUDING the ones whose key looks
/// like a safety pin. `permissions.deny`/`ask` do not come through here: a
/// settings file the selection excluded is not read at all, so it has no half
/// that still applies, which is both the documented reading and what the
/// reference does -- see `permission_rules.loadSourceRules` for the
/// calibration. A key that GRANTS something must stay behind the gate too, or
/// `--setting-sources` would stop meaning anything.
pub fn readSourceIgnoringSelection(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    source: Source,
    flag_path: ?[]const u8,
) !?std.json.Parsed(std.json.Value) {
    // config-layout-01: the user scope reads BOTH `~/.claude/settings.json`
    // (the reference location) and zcode's own `{zcode_home}/settings.json`,
    // merged with zcode winning on a shared key. Every other scope is a
    // single-file read.
    if (source == .user) return readUserSource(allocator);
    // config-layout-missed-149: the policy scope prefers the reference's
    // OS-standard managed-settings.json over zcode's own user-writable
    // policy file -- see `readPolicySource`.
    if (source == .policy) return readPolicySource(allocator);

    // `--settings` takes either inline JSON or a path, and either way it is
    // something the operator typed, so a malformed value there is an error
    // rather than something to ignore; the three repo/user scopes stay lenient
    // (warn and carry on).
    if (source == .flag) {
        const value = effectiveFlagValue(flag_path) orelse return null;
        if (looksLikeInlineJson(value)) {
            return parse_helpers.parseJsonBounded(std.json.Value, allocator, value) catch |err| switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => SettingsReadError.SettingsJsonInvalid,
            };
        }
        return readSettingsFileStrict(allocator, value);
    }

    const path = (try sourcePath(allocator, cwd, source, flag_path)) orelse return null;
    defer allocator.free(path);

    return readSettingsFile(allocator, path);
}

/// Shallow-merge two already-parsed settings objects at the top level,
/// `override`'s keys winning a shared key. Either input may be null (no file
/// present at that path); the result is null only when both are. When only
/// one side has a value, it is returned UNCHANGED (no reparse cost) -- the
/// common case for both call sites below. Consumes (deinits) both inputs
/// when actually merging; the stringify-then-reparse step is required
/// because each side's `Value` aliases its own `Parsed`'s backing memory, so
/// a merged view must be serialized to text before either side is torn
/// down, then reparsed into an independent, freshly-owned `Parsed`. Mirrors
/// the same technique `agents.zig`'s `parseAgentMcpServers` uses to avoid a
/// bespoke deep-clone.
fn mergeSettingsSources(
    allocator: std.mem.Allocator,
    base: ?std.json.Parsed(std.json.Value),
    override: ?std.json.Parsed(std.json.Value),
) !?std.json.Parsed(std.json.Value) {
    var base_v = base;
    var override_v = override;
    if (base_v == null and override_v == null) return null;
    if (base_v == null) return override_v;
    if (override_v == null) return base_v;

    defer base_v.?.deinit();
    defer override_v.?.deinit();

    var merged: std.json.ObjectMap = .empty;
    defer merged.deinit(allocator);

    if (base_v.?.value == .object) {
        var it = base_v.?.value.object.iterator();
        while (it.next()) |entry| try merged.put(allocator, entry.key_ptr.*, entry.value_ptr.*);
    }
    // `override`'s keys are inserted last so `ObjectMap.put`'s overwrite
    // semantics let them win a same-key conflict.
    if (override_v.?.value == .object) {
        var it = override_v.?.value.object.iterator();
        while (it.next()) |entry| try merged.put(allocator, entry.key_ptr.*, entry.value_ptr.*);
    }

    var body = std_io.StringBuilder.init(allocator);
    defer body.deinit();
    try std.json.Stringify.value(std.json.Value{ .object = merged }, .{}, body.writer());

    return parse_helpers.parseJsonBounded(std.json.Value, allocator, body.items()) catch null;
}

/// Why a settings file that EXISTS produced no value. A missing file is not
/// one of these -- that is the normal case and reads as `null`.
pub const SettingsReadError = error{
    /// Present but could not be read (permissions, IO error, a directory).
    SettingsFileUnreadable,
    /// Past the `MAX_SETTINGS_BYTES` cap.
    SettingsFileTooLarge,
    /// Present and readable but not valid JSON.
    SettingsJsonInvalid,
    /// Present but not a regular file: a character/block device, a FIFO or a
    /// socket. Separate from `SettingsFileUnreadable` because the two have
    /// different remedies and because this one is the dangerous case -- see
    /// the regular-file check in `readSettingsFileStrict`.
    SettingsFileNotRegular,
};

/// Shared bounded-JSON-file reader used by every disk-backed source, in its
/// strict form: a missing file reads as `null`, but a file that is present
/// and unusable is an error naming which way it is unusable.
///
/// Every failure mode used to degrade to `null` with no log, no stderr line
/// and no exit code, so a single trailing comma in a deployed
/// managed-settings.json dropped the whole managed deny list and the
/// `allowManaged*Only` switches and started the session fully permissive and
/// silent. The policy and flag sources now propagate this (see `readSource`
/// and `ensurePolicySourceReadable`); user/project/local keep loading through
/// the lenient wrapper below, which warns instead of failing the session.
fn readSettingsFileStrict(allocator: std.mem.Allocator, path: []const u8) !?std.json.Parsed(std.json.Value) {
    // A settings path must name a REGULAR file before anything reads it.
    //
    // Documented (errors, "Settings file exceeds the 2MiB limit"): "Claude
    // Code rejects a `--settings` path that isn't a regular file the same
    // way: a device, FIFO, or socket reports `Error: Cannot use settings file
    // (Not a regular file (device, FIFO, or socket))` followed by the path,
    // and a directory reports an `EISDIR` reason." The same section records
    // why the check exists: "Before v2.1.214, Claude Code read the file with
    // no size check, and a multi-gigabyte file or a device file such as
    // `/dev/zero` grew memory without bound."
    //
    // The size cap alone does not cover this, and that is the whole point. A
    // character device stats as size 0, so `readFileAlloc(.limited(N))`
    // returns NO bytes and never trips the cap -- after which the
    // whitespace-only branch below substitutes `{}` and the session starts
    // with an empty, permissive settings object, exactly as though the
    // operator had passed nothing. `--settings /dev/zero` must fail closed
    // (it is an operator-supplied path that could not be honoured), never
    // degrade to a silent `{}`. A FIFO is the same failure with the opposite
    // symptom: it stats as size 0 and then blocks forever, hanging a CI job.
    //
    // `statFile` follows symlinks, so a symlink to a real settings file keeps
    // working; it is what the link points AT that has to be regular.
    const st = std.Io.Dir.cwd().statFile(rt.io, path, .{}) catch |err| switch (err) {
        error.FileNotFound, error.BadPathName, error.NameTooLong => return null,
        else => return SettingsReadError.SettingsFileUnreadable,
    };
    switch (st.kind) {
        .file => {},
        // A directory is its own documented reason (`EISDIR`), and it is the
        // one non-regular kind that is a plain mistake rather than a hazard.
        .directory => return SettingsReadError.SettingsFileUnreadable,
        else => return SettingsReadError.SettingsFileNotRegular,
    }

    const data = std.Io.Dir.cwd().readFileAlloc(rt.io, path, allocator, .limited(MAX_SETTINGS_BYTES)) catch |err| switch (err) {
        error.FileNotFound => return null,
        error.StreamTooLong => return SettingsReadError.SettingsFileTooLarge,
        error.OutOfMemory => return error.OutOfMemory,
        else => return SettingsReadError.SettingsFileUnreadable,
    };
    defer allocator.free(data);

    const clean = parse_helpers.stripBom(data);
    // Empty / whitespace-only file -> empty object so callers always get a
    // valid object value to read keys from.
    const trimmed = std.mem.trim(u8, clean, " \t\r\n");
    if (trimmed.len == 0) {
        return try parse_helpers.parseJsonBounded(std.json.Value, allocator, "{}");
    }

    return parse_helpers.parseJsonBounded(std.json.Value, allocator, clean) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => SettingsReadError.SettingsJsonInvalid,
    };
}

/// Lenient read for the non-authoritative sources: a present-but-unusable
/// file degrades to `null`, as before, but says so once on stderr instead of
/// vanishing silently.
fn readSettingsFile(allocator: std.mem.Allocator, path: []const u8) !?std.json.Parsed(std.json.Value) {
    return readSettingsFileStrict(allocator, path) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => {
            warnUnusableSettingsFile(path, err);
            return null;
        },
    };
}

/// One-line reason for a `SettingsReadError`, for both the warning above and
/// the fatal startup message.
pub fn readErrorReason(err: anyerror) []const u8 {
    return switch (err) {
        SettingsReadError.SettingsFileTooLarge => "larger than the 256 KiB settings cap",
        SettingsReadError.SettingsJsonInvalid => "not valid JSON",
        SettingsReadError.SettingsFileUnreadable => "present but unreadable",
        // The documented parenthetical, verbatim, so the operator can match
        // the line against the errors page.
        SettingsReadError.SettingsFileNotRegular => "Not a regular file (device, FIFO, or socket)",
        else => "unusable",
    };
}

/// Paths already warned about, so a malformed project settings.json does not
/// print once per hook dispatch. Bounded and lossy on purpose: the ring just
/// suppresses repeats, it is not a correctness mechanism.
var warned_paths: [16]u64 = @splat(0);
var warned_next: usize = 0;

fn warnUnusableSettingsFile(path: []const u8, err: anyerror) void {
    const key = std.hash.Wyhash.hash(0, path);
    for (warned_paths) |seen| if (seen == key) return;
    warned_paths[warned_next % warned_paths.len] = key;
    warned_next += 1;
    std_io.stderrWriter().print(
        "zcode: warning: ignoring {f}: {s}. Settings from this file are NOT in effect.\n",
        .{ @import("display_safe.zig").text(path), readErrorReason(err) },
    ) catch {};
}

/// config-layout-01: user-scope settings resolution. Claude Code's user
/// settings live at `~/.claude/settings.json`; zcode's native equivalent is
/// `{zcode_home}/settings.json` (usually `~/.zcode/settings.json`, or
/// `$XDG_CONFIG_HOME/zcode/settings.json`). Reading both means a machine
/// already configured for Claude Code works with zcode unchanged. When only
/// one file exists, its value is returned unchanged (the common case, and
/// the fast path -- no merge cost). When both exist, the two objects are
/// shallow-merged at the top level with the zcode-native file winning a
/// shared key (repo convention: zcode-specific config wins on conflict).
fn readUserSource(allocator: std.mem.Allocator) !?std.json.Parsed(std.json.Value) {
    var resolved = try paths.resolve(allocator);
    defer resolved.deinit(allocator);
    const zcode_path = try std.fs.path.join(allocator, &.{ resolved.zcode_home, "settings.json" });
    defer allocator.free(zcode_path);
    const claude_path = try paths.claudeHomePathAlloc(allocator, "settings.json");
    defer allocator.free(claude_path);

    const claude_parsed = try readSettingsFile(allocator, claude_path);
    const zcode_parsed = try readSettingsFile(allocator, zcode_path);

    // zcode's own file is the `override` side: its keys win a shared key.
    return mergeSettingsSources(allocator, claude_parsed, zcode_parsed);
}

/// config-layout-missed-149: policy-scope settings resolution. zcode's own
/// `.policy` file lives at `{zcode_home}/policy/settings.json` -- a path
/// under the user's own home directory, which the very user the tier is
/// meant to govern can freely edit. The enterprise managed-settings.json
/// instead lives at a fixed, admin-owned OS path
/// (`paths.managedSettingsJsonPath`) that an unprivileged user cannot write.
///
/// The two are therefore NOT merged. They used to be, shallow-merged at the
/// top level with the OS file winning only the keys it also defined -- so
/// every key the administrator omitted was contributed by the user, at the
/// top of the precedence chain, labelled "enterprise managed settings". An
/// admin file that set `allowManagedPermissionRulesOnly: true` without a
/// `permissions` block handed the user's own `permissions` the policy scope,
/// i.e. made their rules the only ones honoured. A deployed managed file is
/// now the whole tier; zcode's own policy file is read only when no managed
/// file is deployed (including on a platform with no defined managed path),
/// where it is self-governance and cannot escalate anything.
fn readPolicySource(allocator: std.mem.Allocator) !?std.json.Parsed(std.json.Value) {
    const os_path = try paths.managedSettingsJsonPath(allocator);
    defer if (os_path) |p| allocator.free(p);
    if (os_path) |p| {
        // Strict, and NOT merged: see the doc comment above. An
        // administrator-owned file that is present but unusable is an error,
        // never a silent downgrade to the user's own file.
        if (try readSettingsFileStrict(allocator, p)) |os_parsed| return os_parsed;
    }

    // No administrator-owned managed file on this machine, so there is no
    // tier to subvert: zcode's own `{zcode_home}/policy/settings.json` is the
    // user governing themselves, and is read as before.
    var resolved = try paths.resolve(allocator);
    defer resolved.deinit(allocator);
    const zcode_path = try std.fs.path.join(allocator, &.{ resolved.zcode_home, "policy", "settings.json" });
    defer allocator.free(zcode_path);
    return readSettingsFile(allocator, zcode_path);
}

/// Is the policy settings tier an ADMINISTRATOR-OWNED file on this machine,
/// i.e. is `readPolicySource` reading the OS managed-settings.json rather
/// than the user's own `{zcode_home}/policy/settings.json`?
///
/// The distinction is what "the managed tier" means for anything that grants
/// authority by being managed: an `allow` rule that survives a managed
/// `strict` lock, a sandbox grant that survives a managed `sandbox` lock, the
/// "this machine is managed" fact the workspace-trust default keys on. The
/// fallback file sits in the governed user's home and must never count.
pub fn policySourceIsAdminOwned() bool {
    const os_path = paths.managedSettingsJsonPath(rt.gpa) catch return false;
    const p = os_path orelse return false;
    defer rt.gpa.free(p);
    std.Io.Dir.cwd().access(rt.io, p, .{}) catch return false;
    return true;
}

/// Fail-closed startup gate for the authoritative settings source: when an
/// administrator-owned managed-settings.json is deployed and cannot be used,
/// abort instead of running without it. Mirrors the managed TOML path, which
/// already fails closed with "Managed files use strict schema validation and
/// fail closed." Returns the offending path (caller owns it) alongside the
/// error so the message can name the file.
pub fn ensurePolicySourceReadable(allocator: std.mem.Allocator) !void {
    const os_path = try paths.managedSettingsJsonPath(allocator);
    defer if (os_path) |p| allocator.free(p);
    const p = os_path orelse return;
    var parsed = readSettingsFileStrict(allocator, p) catch |err| {
        std_io.stderrWriter().print(
            "error: managed settings error: {s} is {s}. Managed files fail closed; fix or remove the file.\n",
            .{ p, readErrorReason(err) },
        ) catch {};
        return err;
    } orelse return;
    parsed.deinit();
}

/// Fail-closed startup gate for the OTHER authoritative settings source: the
/// `--settings` value the operator typed on the command line.
///
/// `readSourceIgnoringSelection` has always been able to PRODUCE a
/// `SettingsReadError` for this scope -- it routes a non-inline value through
/// `readSettingsFileStrict` and inline JSON through a strict parse -- but
/// nothing ever turned that error into an exit code, because
/// `ensurePolicySourceReadable` had no sibling for the `flag` scope. Every
/// consumer reaches the flag level through `sourceOrder()`, and each of them
/// handles a read failure by carrying on with the other four levels, so an
/// unusable `--settings` meant a session that started fully permissive with
/// nothing on screen and exit 0 -- the same failure mode the policy gate was
/// added to stop, one level down the precedence stack.
///
/// It is a refusal rather than a warning for the reason the strict read
/// exists: `--settings` is level 2 of the documented precedence stack and it
/// is something a human or a launcher typed FOR THIS RUN. A path that cannot
/// be honoured is a wrong instruction, not missing configuration, and the
/// documented behaviour is to exit ("`claude` exits with code 1 at startup
/// instead of loading it").
///
/// Prints the path and the reason before returning the error, so the caller
/// only has to choose an exit code.
pub fn ensureFlagSourceReadable(allocator: std.mem.Allocator, flag_path: ?[]const u8) !void {
    const value = effectiveFlagValue(flag_path) orelse return;

    if (looksLikeInlineJson(value)) {
        var parsed = parse_helpers.parseJsonBounded(std.json.Value, allocator, value) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                std_io.stderrWriter().writeAll(
                    "Error: Invalid JSON provided to --settings\n" ++
                        "  - Pass a JSON object, or a path to a regular settings.json file.\n",
                ) catch {};
                return SettingsReadError.SettingsJsonInvalid;
            },
        };
        parsed.deinit();
        return;
    }

    // A path that does not exist is NOT one of the documented refusals:
    // `readSettingsFileStrict`'s contract is that a missing file reads as
    // "nothing configured there" and only a file that is PRESENT and unusable
    // is an error. Refusing a missing path would be a reading the docs never
    // state, and would break the common launcher pattern of naming a settings
    // path that has not been created yet -- so the `orelse return` below is
    // deliberate, not an oversight.
    var parsed = readSettingsFileStrict(allocator, value) catch |err| {
        std_io.stderrWriter().print(
            "Error: Cannot use settings file ({s}): {s}\n" ++
                "  - Point --settings at a regular JSON settings file, or pass the JSON inline.\n",
            .{ readErrorReason(err), value },
        ) catch {};
        return err;
    } orelse return;
    parsed.deinit();
}

// ── Lenient accessors ──────────────────────────────────────────────────
//
// These tolerate a missing key or a wrong type (return null), mirroring the
// reference's lenient read. They operate on a parsed std.json.Value that is
// expected to be an object; a non-object value yields null for every key.

/// Read a string-valued key from a parsed object. Returns null on missing
/// key, non-object root, or non-string value. The returned slice borrows
/// from the Parsed handle and is valid until that handle is freed.
pub fn getString(value: std.json.Value, key: []const u8) ?[]const u8 {
    const obj = switch (value) {
        .object => |o| o,
        else => return null,
    };
    const entry = obj.get(key) orelse return null;
    return switch (entry) {
        .string => |s| s,
        else => null,
    };
}

/// Read a bool-valued key from a parsed object. Returns null on missing
/// key, non-object root, or non-bool value.
pub fn getBool(value: std.json.Value, key: []const u8) ?bool {
    const obj = switch (value) {
        .object => |o| o,
        else => return null,
    };
    const entry = obj.get(key) orelse return null;
    return switch (entry) {
        .bool => |b| b,
        else => null,
    };
}

/// Read an integer-valued key from a parsed object. Returns null on missing
/// key, non-object root, or non-integer value (config-layout-17: e.g.
/// `cleanupPeriodDays`).
pub fn getInt(value: std.json.Value, key: []const u8) ?i64 {
    const obj = switch (value) {
        .object => |o| o,
        else => return null,
    };
    const entry = obj.get(key) orelse return null;
    return switch (entry) {
        .integer => |n| n,
        else => null,
    };
}

/// Read a number-valued key from a parsed object as an f64. Returns null on
/// missing key, non-object root, or non-numeric value.
///
/// A JSON number is `.float` only when it was written with a fractional part
/// or an exponent, so a fraction-shaped key (`skillListingBudgetFraction`,
/// documented as "a fraction greater than `0` and at most `1`") has to accept
/// `.integer` too or the legitimate boundary `1` would read as absent.
/// `.number_string` is what the parser yields for a literal too wide for i64;
/// it is still a number, so it is parsed rather than dropped.
pub fn getFloat(value: std.json.Value, key: []const u8) ?f64 {
    const obj = switch (value) {
        .object => |o| o,
        else => return null,
    };
    const entry = obj.get(key) orelse return null;
    return switch (entry) {
        .float => |f| f,
        .integer => |n| @floatFromInt(n),
        .number_string => |s| std.fmt.parseFloat(f64, s) catch null,
        else => null,
    };
}

/// Read an array-valued key from a parsed object. Returns null on missing
/// key, non-object root, or non-array value. The returned slice borrows
/// from the Parsed handle and is valid until that handle is freed.
pub fn getArray(value: std.json.Value, key: []const u8) ?[]std.json.Value {
    const obj = switch (value) {
        .object => |o| o,
        else => return null,
    };
    const entry = obj.get(key) orelse return null;
    return switch (entry) {
        .array => |a| a.items,
        else => null,
    };
}

/// Read an object-valued key from a parsed object (e.g. the `permissions`
/// or `hooks` block). Returns null on missing key, non-object root, or
/// non-object value.
pub fn getObject(value: std.json.Value, key: []const u8) ?std.json.Value {
    const obj = switch (value) {
        .object => |o| o,
        else => return null,
    };
    const entry = obj.get(key) orelse return null;
    return switch (entry) {
        .object => entry,
        else => null,
    };
}

/// Merge a scalar bool across all five disk sources in `sourceOrder()`
/// precedence (later sources win). Returns null when no source defines the
/// key. This is the primitive that Task 4 (hooks `disableAllHooks`) and
/// Task 2 (`allowManagedPermissionRulesOnly`) build on.
pub fn mergedScalarBool(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    flag_path: ?[]const u8,
    key: []const u8,
) ?bool {
    var result: ?bool = null;
    for (sourceOrder()) |source| {
        var parsed = (readSource(allocator, cwd, source, flag_path) catch null) orelse continue;
        defer parsed.deinit();
        if (getBool(parsed.value, key)) |b| {
            result = b;
        }
    }
    return result;
}

/// Read a scalar bool from a single source only. Returns null when the
/// source is missing or does not define the key. Used by callers that need
/// to restrict a read to the policy source (e.g.
/// `allowManagedPermissionRulesOnly` is policy-only).
pub fn sourceScalarBool(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    flag_path: ?[]const u8,
    source: Source,
    key: []const u8,
) ?bool {
    var parsed = (readSource(allocator, cwd, source, flag_path) catch null) orelse return null;
    defer parsed.deinit();
    return getBool(parsed.value, key);
}

// ── Tests ──────────────────────────────────────────────────────────────

const testing = std.testing;
const test_helpers = @import("test_helpers.zig");

test "sourceOrder returns user, project, local, flag, policy" {
    const order = sourceOrder();
    try testing.expectEqual(Source.user, order[0]);
    try testing.expectEqual(Source.project, order[1]);
    try testing.expectEqual(Source.local, order[2]);
    try testing.expectEqual(Source.flag, order[3]);
    try testing.expectEqual(Source.policy, order[4]);
}

test "displayName matches reference strings" {
    try testing.expectEqualStrings("enterprise managed settings", Source.policy.displayName());
    try testing.expectEqualStrings("user settings", Source.user.displayName());
    try testing.expectEqualStrings("shared project settings", Source.project.displayName());
    try testing.expectEqualStrings("project local settings", Source.local.displayName());
    try testing.expectEqualStrings("command line arguments", Source.flag.displayName());

    try testing.expectEqualStrings("CLI argument", PermissionRuleSource.cli_arg.displayName());
    try testing.expectEqualStrings("command configuration", PermissionRuleSource.command.displayName());
    try testing.expectEqualStrings("session", PermissionRuleSource.session.displayName());
}

test "readSource reads project and local settings from a tmp dir" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, ".claude");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".claude/settings.json",
        .data = "{\"permissions\":{\"allow\":[\"Read\"]}}",
    });
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".claude/settings.local.json",
        .data = "{\"permissions\":{\"allow\":[\"Write\"]}}",
    });

    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, ".");
    defer alloc.free(cwd);

    var project = (try readSource(alloc, cwd, .project, null)).?;
    defer project.deinit();
    const proj_perms = getObject(project.value, "permissions").?;
    const proj_allow = getArray(proj_perms, "allow").?;
    try testing.expectEqual(@as(usize, 1), proj_allow.len);
    try testing.expectEqualStrings("Read", proj_allow[0].string);

    var local = (try readSource(alloc, cwd, .local, null)).?;
    defer local.deinit();
    const local_perms = getObject(local.value, "permissions").?;
    const local_allow = getArray(local_perms, "allow").?;
    try testing.expectEqual(@as(usize, 1), local_allow.len);
    try testing.expectEqualStrings("Write", local_allow[0].string);
}

test "readSource returns null for a missing source file" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, ".");
    defer alloc.free(cwd);

    // No .claude/ tree was created, so the project source has no file.
    const project = try readSource(alloc, cwd, .project, null);
    try testing.expect(project == null);

    const local = try readSource(alloc, cwd, .local, null);
    try testing.expect(local == null);
}

test "readSource flag source is null when no flag path supplied" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, ".");
    defer alloc.free(cwd);

    const flag = try readSource(alloc, cwd, .flag, null);
    try testing.expect(flag == null);
}

test "readSource reads the explicit flag path" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "custom-settings.json",
        .data = "{\"permissions\":{\"deny\":[\"Bash\"]}}",
    });

    const flag_path = try test_helpers.tmpDirPath(alloc, &tmp, "custom-settings.json");
    defer alloc.free(flag_path);
    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, ".");
    defer alloc.free(cwd);

    var flag = (try readSource(alloc, cwd, .flag, flag_path)).?;
    defer flag.deinit();
    const perms = getObject(flag.value, "permissions").?;
    const deny = getArray(perms, "deny").?;
    try testing.expectEqual(@as(usize, 1), deny.len);
    try testing.expectEqualStrings("Bash", deny[0].string);
}

test "readSource accepts inline JSON for the flag source" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, ".");
    defer alloc.free(cwd);

    // `--settings '{"env":{"BENCH":"x"}}'` is documented ("file-or-json") and
    // was silently dropped: the value went through `sourcePath` as a path, the
    // open failed with FileNotFound and the whole level read as absent.
    var flag = (try readSource(alloc, cwd, .flag, "{\"env\":{\"BENCH\":\"from-flag\"}}")).?;
    defer flag.deinit();
    const env_obj = getObject(flag.value, "env").?;
    try testing.expectEqualStrings("from-flag", getString(env_obj, "BENCH").?);

    // Inline JSON has no path to report.
    try testing.expect((try sourcePath(alloc, cwd, .flag, "{\"a\":1}")) == null);
}

test "malformed inline --settings JSON is an error, not a silently empty level" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, ".");
    defer alloc.free(cwd);

    try testing.expectError(
        SettingsReadError.SettingsJsonInvalid,
        readSource(alloc, cwd, .flag, "{\"env\":{\"A\":\"b\"},}"),
    );
}

test "installFlagSource makes the flag level visible to callers that pass no flag_path" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, ".");
    defer alloc.free(cwd);

    // Every consumer of `sourceOrder()` reads the flag scope with
    // `flag_path = null`, so without the installed value the second-highest
    // level of the documented precedence stack contributed nothing anywhere.
    try testing.expect((try readSource(alloc, cwd, .flag, null)) == null);

    installFlagSource("{\"cleanupPeriodDays\":7}");
    defer installFlagSource(null);
    try testing.expectEqualStrings("{\"cleanupPeriodDays\":7}", installedFlagSource().?);

    var flag = (try readSource(alloc, cwd, .flag, null)).?;
    defer flag.deinit();
    try testing.expectEqual(@as(i64, 7), getInt(flag.value, "cleanupPeriodDays").?);
}

test "a scope --setting-sources left out contributes nothing" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, ".claude");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".claude/settings.json",
        .data = "{\"env\":{\"A\":\"project\"}}",
    });
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".claude/settings.local.json",
        .data = "{\"env\":{\"A\":\"local\"}}",
    });

    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, ".");
    defer alloc.free(cwd);

    // `--setting-sources user`: neither repository file is read at all.
    installEnabledSources(.{ .user = true, .project = false, .local = false });
    defer installEnabledSources(null);

    try testing.expect((try readSource(alloc, cwd, .project, null)) == null);
    try testing.expect((try readSource(alloc, cwd, .local, null)) == null);
    // The forced levels are unaffected by the flag.
    try testing.expect(sourceEnabled(.policy));
    try testing.expect(sourceEnabled(.flag));

    // And with the default (no flag) both come back.
    installEnabledSources(null);
    var project = (try readSource(alloc, cwd, .project, null)).?;
    defer project.deinit();
    try testing.expect(getObject(project.value, "env") != null);
}

test "readSource treats empty file as empty object" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, ".claude");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".claude/settings.json",
        .data = "   \n  ",
    });

    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, ".");
    defer alloc.free(cwd);

    var project = (try readSource(alloc, cwd, .project, null)).?;
    defer project.deinit();
    // Empty object -> no permissions key.
    try testing.expect(getObject(project.value, "permissions") == null);
}

test "lenient accessors tolerate wrong types and missing keys" {
    const alloc = testing.allocator;
    var parsed = try parse_helpers.parseJsonBounded(
        std.json.Value,
        alloc,
        "{\"s\":\"hi\",\"b\":true,\"a\":[1,2],\"n\":5}",
    );
    defer parsed.deinit();

    try testing.expectEqualStrings("hi", getString(parsed.value, "s").?);
    try testing.expectEqual(true, getBool(parsed.value, "b").?);
    try testing.expectEqual(@as(usize, 2), getArray(parsed.value, "a").?.len);
    try testing.expectEqual(@as(i64, 5), getInt(parsed.value, "n").?);

    // Wrong type -> null.
    try testing.expect(getString(parsed.value, "b") == null);
    try testing.expect(getBool(parsed.value, "s") == null);
    try testing.expect(getArray(parsed.value, "n") == null);
    try testing.expect(getInt(parsed.value, "s") == null);
    // Missing key -> null.
    try testing.expect(getString(parsed.value, "missing") == null);
}

test "bench-r20: getFloat reads every numeric spelling and nothing else" {
    const alloc = testing.allocator;
    var parsed = try parse_helpers.parseJsonBounded(
        std.json.Value,
        alloc,
        "{\"frac\":0.0001,\"one\":1,\"zero\":0,\"neg\":-0.5,\"huge\":1e400,\"s\":\"0.02\",\"b\":true}",
    );
    defer parsed.deinit();

    try testing.expectEqual(@as(f64, 0.0001), getFloat(parsed.value, "frac").?);
    // An integral literal is `.integer`, not `.float`: a fraction key's
    // documented boundary of 1 must not read as absent.
    try testing.expectEqual(@as(f64, 1), getFloat(parsed.value, "one").?);
    // Out-of-range values come back as themselves -- the RANGE is the
    // caller's to judge, so that an invalid value is distinguishable from an
    // absent key.
    try testing.expectEqual(@as(f64, 0), getFloat(parsed.value, "zero").?);
    try testing.expectEqual(@as(f64, -0.5), getFloat(parsed.value, "neg").?);
    // Too wide for i64/f64 arrives as `.number_string`, which is still a
    // number.
    try testing.expect(getFloat(parsed.value, "huge") != null);

    // Wrong type -> null, including the string spelling of a number.
    try testing.expect(getFloat(parsed.value, "s") == null);
    try testing.expect(getFloat(parsed.value, "b") == null);
    try testing.expect(getFloat(parsed.value, "missing") == null);
}

// config-layout-01: user-scope settings.json falls back to
// `~/.claude/settings.json`, with zcode's own `~/.zcode/settings.json`
// winning on a shared key. Both tests override HOME (and blank
// XDG_CONFIG_HOME so no stray real value redirects zcode_home away from
// HOME) so `paths.resolve()` -- which readUserSource calls internally --
// resolves against the tmp dir instead of the real machine's HOME.
const env_mod = @import("env.zig");

test "config-layout-01: user source falls back to ~/.claude/settings.json when ~/.zcode has none" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    defer env_mod.clearOverrides();
    try env_mod.setOverride("HOME", root);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");

    try tmp.dir.createDirPath(rt.io, ".claude");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".claude/settings.json",
        .data = "{\"permissions\":{\"allow\":[\"Read\"]}}",
    });

    // No ~/.zcode/settings.json exists at all.
    var user = (try readSource(alloc, root, .user, null)).?;
    defer user.deinit();
    const perms = getObject(user.value, "permissions").?;
    const allow = getArray(perms, "allow").?;
    try testing.expectEqual(@as(usize, 1), allow.len);
    try testing.expectEqualStrings("Read", allow[0].string);
}

test "config-layout-01: when both ~/.claude and ~/.zcode settings.json define a key, ~/.zcode wins" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    defer env_mod.clearOverrides();
    try env_mod.setOverride("HOME", root);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");

    try tmp.dir.createDirPath(rt.io, ".claude");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".claude/settings.json",
        .data = "{\"permissions\":{\"allow\":[\"Read\"]},\"theme\":\"claude-theme\"}",
    });
    try tmp.dir.createDirPath(rt.io, ".zcode");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/settings.json",
        .data = "{\"permissions\":{\"allow\":[\"Write\"]}}",
    });

    var user = (try readSource(alloc, root, .user, null)).?;
    defer user.deinit();

    // Conflicting key ("permissions"): the zcode-native file wins.
    const perms = getObject(user.value, "permissions").?;
    const allow = getArray(perms, "allow").?;
    try testing.expectEqual(@as(usize, 1), allow.len);
    try testing.expectEqualStrings("Write", allow[0].string);

    // Key only ~/.claude/settings.json defines survives the merge.
    try testing.expectEqualStrings("claude-theme", getString(user.value, "theme").?);
}

// config-layout-missed-149: policy-scope settings.json additionally reads
// the reference's OS-standard managed-settings.json (via the
// ZCODE_MANAGED_SETTINGS_JSON test override, since the real path is a fixed
// system location test fixtures must never touch), winning on a shared key
// over zcode's own user-writable `{zcode_home}/policy/settings.json`.
test "config-layout-missed-149: policy source falls back to the OS managed-settings.json when zcode's policy file has none" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    defer env_mod.clearOverrides();
    try env_mod.setOverride("HOME", root);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");

    const managed_path = try std.fs.path.join(alloc, &.{ root, "managed-settings.json" });
    defer alloc.free(managed_path);
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "managed-settings.json",
        .data = "{\"permissions\":{\"allow\":[\"Read\"]}}",
    });
    try env_mod.setOverride("ZCODE_MANAGED_SETTINGS_JSON", managed_path);

    // No `{zcode_home}/policy/settings.json` exists at all.
    var policy = (try readSource(alloc, root, .policy, null)).?;
    defer policy.deinit();
    const perms = getObject(policy.value, "permissions").?;
    const allow = getArray(perms, "allow").?;
    try testing.expectEqual(@as(usize, 1), allow.len);
    try testing.expectEqualStrings("Read", allow[0].string);
}

test "a deployed OS managed-settings.json is the whole policy tier" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    defer env_mod.clearOverrides();
    try env_mod.setOverride("HOME", root);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");

    const managed_path = try std.fs.path.join(alloc, &.{ root, "managed-settings.json" });
    defer alloc.free(managed_path);
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "managed-settings.json",
        .data = "{\"permissions\":{\"allow\":[\"Read\"]}}",
    });
    try env_mod.setOverride("ZCODE_MANAGED_SETTINGS_JSON", managed_path);

    try tmp.dir.createDirPath(rt.io, ".zcode/policy");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/policy/settings.json",
        .data = "{\"permissions\":{\"allow\":[\"Write\"]},\"theme\":\"zcode-theme\"}",
    });

    var policy = (try readSource(alloc, root, .policy, null)).?;
    defer policy.deinit();

    // Conflicting key ("permissions"): the OS-standard managed file wins --
    // it is meant to be authoritative over zcode's own user-writable file.
    const perms = getObject(policy.value, "permissions").?;
    const allow = getArray(perms, "allow").?;
    try testing.expectEqual(@as(usize, 1), allow.len);
    try testing.expectEqualStrings("Read", allow[0].string);

    // And a key the administrator did NOT define is no longer contributed by
    // the user-writable file: the two used to be shallow-merged, so anything
    // the managed file omitted arrived at the top of the precedence chain
    // labelled "enterprise managed settings".
    try testing.expect(getString(policy.value, "theme") == null);
}

test "an unusable deployed managed-settings.json fails closed instead of falling back to the user's policy file" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    defer env_mod.clearOverrides();
    try env_mod.setOverride("HOME", root);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");

    const managed_path = try std.fs.path.join(alloc, &.{ root, "managed-settings.json" });
    defer alloc.free(managed_path);
    // One trailing comma -- the typo that used to drop the entire managed
    // deny list and every allowManaged*Only switch, silently.
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "managed-settings.json",
        .data = "{\"permissions\":{\"deny\":[\"Bash\"]},}",
    });
    try env_mod.setOverride("ZCODE_MANAGED_SETTINGS_JSON", managed_path);

    try tmp.dir.createDirPath(rt.io, ".zcode/policy");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/policy/settings.json",
        .data = "{\"permissions\":{\"allow\":[\"Bash\"]}}",
    });

    try testing.expectError(SettingsReadError.SettingsJsonInvalid, readSource(alloc, root, .policy, null));
    try testing.expectError(SettingsReadError.SettingsJsonInvalid, ensurePolicySourceReadable(alloc));
}

test "an oversize managed-settings.json is an error, not an empty policy tier" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    defer env_mod.clearOverrides();
    try env_mod.setOverride("HOME", root);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");

    const big = try alloc.alloc(u8, MAX_SETTINGS_BYTES + 1);
    defer alloc.free(big);
    @memset(big, ' ');
    const managed_path = try std.fs.path.join(alloc, &.{ root, "managed-settings.json" });
    defer alloc.free(managed_path);
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "managed-settings.json", .data = big });
    try env_mod.setOverride("ZCODE_MANAGED_SETTINGS_JSON", managed_path);

    try testing.expectError(SettingsReadError.SettingsFileTooLarge, ensurePolicySourceReadable(alloc));
}

test "bench-r15 settings flag: a device file is refused rather than read as an empty object" {
    const alloc = testing.allocator;
    defer env_mod.clearOverrides();

    // /dev/null is a character device on both platforms this suite runs on,
    // and (unlike /dev/zero) it cannot hang a test if the check regresses --
    // the kind check is what is under test, not the read.
    const dev = "/dev/null";
    const st = std.Io.Dir.cwd().statFile(rt.io, dev, .{}) catch return error.SkipZigTest;
    if (st.kind == .file) return error.SkipZigTest;

    // The bug this pins: a character device stats as size 0, so the bounded
    // read returned no bytes, the whitespace-only branch substituted "{}",
    // and the operator's level-2 settings silently became an empty object.
    try testing.expectError(
        SettingsReadError.SettingsFileNotRegular,
        readSourceIgnoringSelection(alloc, "/nonexistent-cwd", .flag, dev),
    );
    try testing.expectError(
        SettingsReadError.SettingsFileNotRegular,
        ensureFlagSourceReadable(alloc, dev),
    );
    try testing.expectEqualStrings(
        "Not a regular file (device, FIFO, or socket)",
        readErrorReason(SettingsReadError.SettingsFileNotRegular),
    );
}

test "bench-r15 settings flag: the startup gate accepts a real file and inline JSON" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    defer env_mod.clearOverrides();

    try tmp.dir.writeFile(rt.io, .{ .sub_path = "ok.json", .data = "{\"model\":\"m\"}\n" });
    const ok_path = try test_helpers.tmpDirPath(alloc, &tmp, "ok.json");
    defer alloc.free(ok_path);

    try ensureFlagSourceReadable(alloc, ok_path);
    try ensureFlagSourceReadable(alloc, "{\"model\":\"m\"}");
    // A missing path stays non-fatal: only a file that is PRESENT and
    // unusable is a refusal.
    try ensureFlagSourceReadable(alloc, "/definitely/not/here/settings.json");
    // No --settings at all is the overwhelmingly common case.
    try ensureFlagSourceReadable(alloc, null);
}

test "bench-r15 settings flag: the startup gate refuses invalid JSON and a directory" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    defer env_mod.clearOverrides();

    try tmp.dir.writeFile(rt.io, .{ .sub_path = "bad.json", .data = "{not json" });
    const bad_path = try test_helpers.tmpDirPath(alloc, &tmp, "bad.json");
    defer alloc.free(bad_path);
    try testing.expectError(
        SettingsReadError.SettingsJsonInvalid,
        ensureFlagSourceReadable(alloc, bad_path),
    );
    try testing.expectError(
        SettingsReadError.SettingsJsonInvalid,
        ensureFlagSourceReadable(alloc, "{\"model\":"),
    );

    // A directory keeps its own documented reason (`EISDIR`) rather than
    // being lumped in with the device/FIFO/socket kinds.
    const dir_path = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(dir_path);
    try testing.expectError(
        SettingsReadError.SettingsFileUnreadable,
        ensureFlagSourceReadable(alloc, dir_path),
    );
}

test "a malformed project settings.json still loads leniently" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    try tmp.dir.createDirPath(rt.io, ".claude");
    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".claude/settings.json", .data = "{not json" });

    // Repo-supplied settings must never be able to abort the session, so this
    // stays lenient -- but it now warns on stderr instead of vanishing.
    try testing.expect((try readSource(alloc, root, .project, null)) == null);
}

test "mergedScalarBool lets later sources win" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // project sets key=false, local sets key=true. local is later in
    // sourceOrder() so it must win.
    try tmp.dir.createDirPath(rt.io, ".claude");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".claude/settings.json",
        .data = "{\"disableAllHooks\":false}",
    });
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".claude/settings.local.json",
        .data = "{\"disableAllHooks\":true}",
    });

    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, ".");
    defer alloc.free(cwd);

    const merged = mergedScalarBool(alloc, cwd, null, "disableAllHooks");
    try testing.expectEqual(@as(?bool, true), merged);

    // A key no source defines -> null.
    const absent = mergedScalarBool(alloc, cwd, null, "neverDefined");
    try testing.expect(absent == null);
}

test "bench-r5 restricted: --restricted disables the three file scopes and keeps policy and flag" {
    // Documented (cli-reference, `--restricted`): the flag "loads only
    // managed settings and `--settings`". Nothing but the tool-set filter in
    // `agent_tools.zig` used to consult the flag, so an `allow` rule in
    // `~/.claude/settings.json` or in the checked-out repository's
    // `.claude/settings.json` still approved tool calls inside a restricted
    // session -- the one scope an evaluation harness must not be able to
    // widen for the process it is evaluating.
    defer installEnabledSources(null);

    installEnabledSources(selectionFor(true, null));
    try testing.expect(!sourceEnabled(.user));
    try testing.expect(!sourceEnabled(.project));
    try testing.expect(!sourceEnabled(.local));
    // The other half of the same sentence: these two are how a launcher
    // grants what it does want, so they survive.
    try testing.expect(sourceEnabled(.policy));
    try testing.expect(sourceEnabled(.flag));
}

test "bench-r5 restricted: --restricted only ever subtracts scopes, never restores one" {
    // Fail closed on a combination nobody designed for: `--restricted
    // --setting-sources user` must not re-open the user scope, because
    // restricted mode is a promise about the sandbox and a flag pair it did
    // not anticipate has to narrow it rather than widen it.
    defer installEnabledSources(null);

    installEnabledSources(selectionFor(true, .{ .user = true, .project = true, .local = true }));
    try testing.expect(!sourceEnabled(.user));
    try testing.expect(!sourceEnabled(.project));
    try testing.expect(!sourceEnabled(.local));

    // Without `--restricted`, `--setting-sources` is honoured as given...
    installEnabledSources(selectionFor(false, .{ .user = true, .project = false, .local = false }));
    try testing.expect(sourceEnabled(.user));
    try testing.expect(!sourceEnabled(.project));
    try testing.expect(!sourceEnabled(.local));

    // ...and with neither flag, every scope loads.
    installEnabledSources(selectionFor(false, null));
    try testing.expect(sourceEnabled(.user));
    try testing.expect(sourceEnabled(.project));
    try testing.expect(sourceEnabled(.local));
}
