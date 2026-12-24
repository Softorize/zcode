//! Org-managed per-plugin policy (plugins-07).
//!
//! An administrator can force-disable (or protect) individual plugins via a
//! managed-settings file, parallel to the reference's `policySettings`:
//!   - `utils/plugins/pluginPolicy.ts:17-20` - `isPluginBlockedByPolicy(id)` is
//!     true when `policySettings.enabledPlugins[id] === false`.
//!   - `utils/plugins/managedPlugins.ts:8-31` - `getManagedPluginNames` returns
//!     the set of `name@marketplace` boolean-keyed names (true OR false).
//!
//! Policy is the strongest authority: it beats both the user and workspace
//! `enabledPlugins` maps (plugins-01) and the install chokepoint. A
//! policy-blocked plugin can never be installed or enabled, and a
//! policy-managed plugin (any boolean entry) cannot be disabled by the user.
//!
//! On-disk format. zcode's managed *config* (`managed.toml`, read by
//! `config_parse.zig:resolveManagedConfigPath`) is flat TOML key=value and
//! cannot hold a nested `enabledPlugins` map. So the plugin policy lives in a
//! dedicated JSON file `policy_plugins.json` placed in the SAME directory as
//! the managed config (the admin-deployed, root-owned location), shaped:
//!   {"enabledPlugins": {"evil@market": false, "blessed@market": true}}
//! Deriving the path from the managed-config path means it inherits the same
//! deployment surface (MDM/Jamf/Ansible) and the same `ZCODE_MANAGED_CONFIG`
//! override used for CI/testing, with no new env var to register. Like every
//! managed file, its presence alone counts as a deployment
//! (`config_parse.managedFileDeployed`), so that override cannot move it once
//! an administrator has put it in place. A file that is present but broken
//! fails closed; see `readPolicy`.
//!
//! This is a SEPARATE mechanism from `config.zig:managed_locked_keys`
//! (config-key locking). They happen to share a deployment directory but mean
//! different things: locked keys freeze config fields; this blocks plugins.

const std = @import("std");
const rt = @import("zcode_runtime");
const std_io = @import("std_io.zig");
const config_parse = @import("config_parse.zig");
const parse_helpers = @import("parse_helpers.zig");

const enabled_plugins_key = "enabledPlugins";
const policy_file_name = config_parse.plugin_policy_file_name;

/// Cap for the policy file. A real policy map is a handful of short keys;
/// 1 MiB is far larger than any legitimate map and guards against a hostile
/// hand-edited file. readFileAlloc(.limited) yields error.StreamTooLong when
/// exceeded (0.16 footgun: NOT error.FileTooBig).
const max_policy_bytes: usize = 1 * 1024 * 1024;

/// Resolve the managed plugin-policy file path: `policy_plugins.json` in the
/// same directory as the managed config. Returns null when no managed-config
/// location is known for this platform (e.g. an unsupported OS with no
/// ZCODE_MANAGED_CONFIG override), in which case there is no policy in effect.
/// Caller owns the returned slice.
fn policyPath(allocator: std.mem.Allocator) !?[]u8 {
    const managed_path = (try config_parse.resolveManagedConfigPath(allocator)) orelse return null;
    defer allocator.free(managed_path);
    const dir = std.fs.path.dirname(managed_path) orelse ".";
    const joined = try std.fs.path.join(allocator, &.{ dir, policy_file_name });
    return joined;
}

/// Read the managed `enabledPlugins` map. Returns the parsed JSON handle (the
/// caller must `deinit` it), or null when no policy file is deployed.
///
/// A file that IS deployed but cannot be used -- unreadable, oversized, not
/// JSON, not an object, or an `enabledPlugins` that is not an object -- is
/// `error.PluginPolicyInvalid`, and every caller fails CLOSED on it: installs
/// are refused and plugins load disabled until the file is fixed (NET-22,
/// POLICY-13). This used to degrade to "no policy", so one stray comma in the
/// administrator's block-list re-enabled every plugin it blocked, silently.
/// The file and the reason are printed once per process.
const ParsedPolicy = struct {
    parsed: std.json.Parsed(std.json.Value),

    fn enabledMap(self: *const ParsedPolicy) ?std.json.ObjectMap {
        if (self.parsed.value != .object) return null;
        const ep = self.parsed.value.object.get(enabled_plugins_key) orelse return null;
        if (ep != .object) return null;
        return ep.object;
    }

    fn deinit(self: *ParsedPolicy) void {
        self.parsed.deinit();
    }
};

fn readPolicy(allocator: std.mem.Allocator) !?ParsedPolicy {
    const path = (try policyPath(allocator)) orelse return null;
    defer allocator.free(path);

    const bytes = std.Io.Dir.cwd().readFileAlloc(rt.io, path, allocator, .limited(max_policy_bytes)) catch |err| switch (err) {
        error.FileNotFound => return null,
        error.StreamTooLong => return invalidPolicy(path, "it exceeds the 1 MiB size limit"),
        else => return invalidPolicy(path, @errorName(err)),
    };
    defer allocator.free(bytes);

    var parsed = parse_helpers.parseJsonBounded(std.json.Value, allocator, parse_helpers.stripBom(bytes)) catch
        return invalidPolicy(path, "it is not valid JSON");
    errdefer parsed.deinit();
    if (parsed.value != .object) return invalidPolicy(path, "the top level is not a JSON object");
    if (parsed.value.object.get(enabled_plugins_key)) |ep| {
        if (ep != .object) return invalidPolicy(path, "\"enabledPlugins\" is not an object");
    }
    return .{ .parsed = parsed };
}

var invalid_policy_reported: bool = false;

fn invalidPolicy(path: []const u8, reason: []const u8) error{PluginPolicyInvalid} {
    if (!invalid_policy_reported) {
        invalid_policy_reported = true;
        std_io.stderrWriter().print(
            "error: the managed plugin policy {s} cannot be used: {s}.\n  - Until it is fixed, plugins load disabled and installs are refused (fail closed).\n  - Ask whoever manages this machine to fix the file; `zcode doctor enterprise` reports it as plugin_policy.\n",
            .{ path, reason },
        ) catch {};
    }
    return error.PluginPolicyInvalid;
}

/// What `zcode doctor enterprise` reports: the resolved path and whether the
/// file is absent, usable, or broken (with the reason). Caller owns `path`.
pub const Status = struct {
    path: ?[]u8,
    state: enum { absent, ok, invalid },
    blocked: usize = 0,
};

pub fn status(allocator: std.mem.Allocator) !Status {
    const path = try policyPath(allocator);
    errdefer if (path) |p| allocator.free(p);
    var policy = readPolicy(allocator) catch |err| switch (err) {
        error.PluginPolicyInvalid => return .{ .path = path, .state = .invalid },
        else => return err,
    } orelse return .{ .path = path, .state = .absent };
    defer policy.deinit();
    var blocked: usize = 0;
    if (policy.enabledMap()) |map| {
        var it = map.iterator();
        while (it.next()) |kv| switch (kv.value_ptr.*) {
            .bool => |b| if (!b) {
                blocked += 1;
            },
            else => {},
        };
    }
    return .{ .path = path, .state = .ok, .blocked = blocked };
}

/// True when org policy force-disables `plugin_id` (`enabledPlugins[id] ===
/// false`). Mirrors `isPluginBlockedByPolicy`. An absent entry, a `true`
/// entry, an array entry, or no policy file at all all return false (only an
/// explicit `false` blocks).
pub fn isBlockedByPolicy(allocator: std.mem.Allocator, plugin_id: []const u8) !bool {
    return isAnyBlockedByPolicy(allocator, &.{plugin_id});
}

/// True when org policy force-disables ANY of `plugin_ids`, reading the policy
/// file once.
///
/// A plugin can answer to more than one id: a `--plugin-dir` plugin is
/// `<name>@inline` (`plugins.PluginOrigin`) but was `<name>@local` before that
/// origin existed, which is the spelling an administrator's deployed
/// `policy_plugins.json` has -- `@local` is the only id zcode ever produced
/// for such a plugin. Matching only the canonical id would hand back exactly
/// the bypass this control exists to prevent: copy a force-disabled plugin's
/// directory and pass `--plugin-dir`. It would also leave the two halves of
/// the mechanism disagreeing, since `isNameManaged` -- the half that forbids
/// the USER disabling a managed plugin -- already matches the bare NAME across
/// every origin. The force-disable half must never be narrower than the
/// protection half, so `plugins.parseManifestFile` passes both ids here and an
/// explicit `false` on either one blocks.
///
/// Unlike the user/workspace `enabledPlugins` fallback in
/// `plugin_settings.effectiveEnabledWithLegacyId`, this is not a
/// "canonical-id-wins" lookup: policy is the strongest authority, so a `true`
/// entry on one id does not lift a `false` on the other. Fail closed.
pub fn isAnyBlockedByPolicy(allocator: std.mem.Allocator, plugin_ids: []const []const u8) !bool {
    var policy = (try readPolicy(allocator)) orelse return false;
    defer policy.deinit();

    const map = policy.enabledMap() orelse return false;
    for (plugin_ids) |plugin_id| {
        const entry = map.get(plugin_id) orelse continue;
        switch (entry) {
            .bool => |b| if (b == false) return true,
            else => {},
        }
    }
    return false;
}

/// The set of plugin NAMES (the part before `@`) that org policy manages, i.e.
/// has a boolean entry for (true OR false). Mirrors `getManagedPluginNames`:
/// only `name@marketplace` boolean-keyed ids are protected; legacy array-form
/// or non-`@` keys are ignored. A managed plugin cannot be disabled by the user
/// (a `true` entry protects it; a `false` entry blocks it outright). Returns an
/// empty slice when no policy declares any boolean plugin entry. Caller owns the
/// returned slice and each member.
pub fn managedPluginNames(allocator: std.mem.Allocator) ![]const []const u8 {
    var policy = (try readPolicy(allocator)) orelse return &[_][]const u8{};
    defer policy.deinit();

    const map = policy.enabledMap() orelse return &[_][]const u8{};

    var names = std.array_list.Managed([]const u8).init(allocator);
    errdefer {
        for (names.items) |n| allocator.free(n);
        names.deinit();
    }

    var it = map.iterator();
    while (it.next()) |kv| {
        const id = kv.key_ptr.*;
        // Only boolean entries on a `name@marketplace` id are protected
        // (managedPlugins.ts:18). Skip array/legacy forms and bare keys.
        if (kv.value_ptr.* != .bool) continue;
        const at = std.mem.indexOfScalar(u8, id, '@') orelse continue;
        const name = id[0..at];
        if (name.len == 0) continue;
        // Dedupe: the same name across two marketplaces collapses to one.
        var seen = false;
        for (names.items) |existing| {
            if (std.mem.eql(u8, existing, name)) {
                seen = true;
                break;
            }
        }
        if (seen) continue;
        try names.append(try allocator.dupe(u8, name));
    }

    return names.toOwnedSlice();
}

/// True when the plugin NAME is policy-managed (has any boolean policy entry),
/// so the user must not be allowed to disable it. Convenience over
/// `managedPluginNames` for the disable chokepoint.
pub fn isNameManaged(allocator: std.mem.Allocator, name: []const u8) !bool {
    const names = try managedPluginNames(allocator);
    defer {
        for (names) |n| allocator.free(n);
        allocator.free(names);
    }
    for (names) |n| {
        if (std.mem.eql(u8, n, name)) return true;
    }
    return false;
}

pub fn freeNames(allocator: std.mem.Allocator, names: []const []const u8) void {
    for (names) |n| allocator.free(n);
    allocator.free(names);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;
const test_helpers = @import("test_helpers.zig");

const ManagedPin = struct {
    prev: ?[]u8,

    fn set(allocator: std.mem.Allocator, path: []const u8) !ManagedPin {
        const env = @import("env.zig");
        const prev = env.getOwned(allocator, "ZCODE_MANAGED_CONFIG") catch null;
        const path_z = try allocator.dupeSentinel(u8, path, 0);
        defer allocator.free(path_z);
        _ = setenv("ZCODE_MANAGED_CONFIG", path_z, 1);
        return .{ .prev = prev };
    }

    fn deinit(self: *ManagedPin, allocator: std.mem.Allocator) void {
        if (self.prev) |p| {
            const z = allocator.dupeSentinel(u8, p, 0) catch null;
            if (z) |zz| {
                _ = setenv("ZCODE_MANAGED_CONFIG", zz, 1);
                allocator.free(zz);
            }
            allocator.free(p);
        } else {
            _ = unsetenv("ZCODE_MANAGED_CONFIG");
        }
    }
};

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

/// Write a managed policy file at `<dir>/policy_plugins.json` with the given
/// raw JSON body, and return the managed-config path (`<dir>/managed.toml`)
/// that ZCODE_MANAGED_CONFIG must point at. Caller owns the returned slice.
fn writePolicyFile(allocator: std.mem.Allocator, dir: []const u8, body: []const u8) ![]u8 {
    const policy_full = try std.fs.path.join(allocator, &.{ dir, policy_file_name });
    defer allocator.free(policy_full);
    try std.Io.Dir.cwd().writeFile(rt.io, .{ .sub_path = policy_full, .data = body });
    return std.fs.path.join(allocator, &.{ dir, "managed.toml" });
}

test "Task 17.7: isBlockedByPolicy true for an explicit false entry" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try test_helpers.tmpDirCwd(allocator, &tmp);
    defer allocator.free(dir);

    const managed_path = try writePolicyFile(
        allocator,
        dir,
        "{\"enabledPlugins\":{\"evil@market\":false}}",
    );
    defer allocator.free(managed_path);

    var pin = try ManagedPin.set(allocator, managed_path);
    defer pin.deinit(allocator);

    try testing.expect(try isBlockedByPolicy(allocator, "evil@market"));
    // A different id, a true entry, and an absent file all do NOT block.
    try testing.expect(!try isBlockedByPolicy(allocator, "good@market"));
}

test "Task 17.7: isBlockedByPolicy false for true entry and absent file" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try test_helpers.tmpDirCwd(allocator, &tmp);
    defer allocator.free(dir);

    const managed_path = try writePolicyFile(
        allocator,
        dir,
        "{\"enabledPlugins\":{\"blessed@market\":true}}",
    );
    defer allocator.free(managed_path);

    var pin = try ManagedPin.set(allocator, managed_path);
    defer pin.deinit(allocator);

    // A protected (true) plugin is NOT blocked; install is allowed.
    try testing.expect(!try isBlockedByPolicy(allocator, "blessed@market"));
}

test "Task 17.7: managedPluginNames returns names and ignores array-form entries" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try test_helpers.tmpDirCwd(allocator, &tmp);
    defer allocator.free(dir);

    // evil@market => boolean (managed). owner/repo array form => ignored.
    // bareKey (no @) => ignored.
    const managed_path = try writePolicyFile(
        allocator,
        dir,
        "{\"enabledPlugins\":{\"evil@market\":false,\"legacy@old\":[\"^1.0.0\"],\"barekey\":true}}",
    );
    defer allocator.free(managed_path);

    var pin = try ManagedPin.set(allocator, managed_path);
    defer pin.deinit(allocator);

    const names = try managedPluginNames(allocator);
    defer freeNames(allocator, names);

    try testing.expectEqual(@as(usize, 1), names.len);
    try testing.expectEqualStrings("evil", names[0]);

    try testing.expect(try isNameManaged(allocator, "evil"));
    try testing.expect(!try isNameManaged(allocator, "legacy"));
}

test "Task 17.7: no policy file means nothing is blocked or managed" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try test_helpers.tmpDirCwd(allocator, &tmp);
    defer allocator.free(dir);

    // Point at a managed.toml whose dir has NO policy_plugins.json.
    const managed_path = try std.fs.path.join(allocator, &.{ dir, "managed.toml" });
    defer allocator.free(managed_path);

    var pin = try ManagedPin.set(allocator, managed_path);
    defer pin.deinit(allocator);

    try testing.expect(!try isBlockedByPolicy(allocator, "anything@market"));
    const names = try managedPluginNames(allocator);
    defer freeNames(allocator, names);
    try testing.expectEqual(@as(usize, 0), names.len);
}

test "NET-22: a malformed policy_plugins.json fails closed instead of meaning no policy" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try test_helpers.tmpDirCwd(allocator, &tmp);
    defer allocator.free(dir);

    // The exact typo from the finding: one trailing comma.
    const managed_path = try writePolicyFile(allocator, dir, "{\"enabledPlugins\":{\"corp-lint@local\":false,}}");
    defer allocator.free(managed_path);
    var pin = try ManagedPin.set(allocator, managed_path);
    defer pin.deinit(allocator);

    try testing.expectError(error.PluginPolicyInvalid, isBlockedByPolicy(allocator, "corp-lint@local"));
    try testing.expectError(error.PluginPolicyInvalid, isBlockedByPolicy(allocator, "anything@local"));
    const st = try status(allocator);
    defer if (st.path) |p| allocator.free(p);
    try testing.expect(st.state == .invalid);

    // The other broken shapes are refused the same way.
    for ([_][]const u8{ "[]", "{\"enabledPlugins\":[\"x\"]}", "not json" }) |body| {
        const p = try writePolicyFile(allocator, dir, body);
        allocator.free(p);
        try testing.expectError(error.PluginPolicyInvalid, isBlockedByPolicy(allocator, "x@local"));
    }

    // A well-formed file is read normally again.
    const ok_path = try writePolicyFile(allocator, dir, "{\"enabledPlugins\":{\"corp-lint@local\":false}}");
    allocator.free(ok_path);
    try testing.expect(try isBlockedByPolicy(allocator, "corp-lint@local"));
    const ok_st = try status(allocator);
    defer if (ok_st.path) |p| allocator.free(p);
    try testing.expect(ok_st.state == .ok);
    try testing.expectEqual(@as(usize, 1), ok_st.blocked);
}

test "POLICY-13: a deployed policy_plugins.json alone pins the managed directory" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try test_helpers.tmpDirCwd(allocator, &tmp);
    defer allocator.free(dir);
    // The "system" directory holds ONLY the plugin policy, no managed.toml.
    const default_managed = try writePolicyFile(allocator, dir, "{\"enabledPlugins\":{\"evil@local\":false}}");
    defer allocator.free(default_managed);
    try testing.expect(config_parse.managedFileDeployed(default_managed));

    var pin = try ManagedPin.set(allocator, "/tmp/zcode-user-chosen/managed.toml");
    defer pin.deinit(allocator);
    const resolved = (try config_parse.resolveManagedConfigPathWithDefault(allocator, default_managed)).?;
    defer allocator.free(resolved);
    try testing.expectEqualStrings(default_managed, resolved);
}
