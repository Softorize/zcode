//! Collect MCP servers contributed by enabled plugins (plugins-03).
//!
//! An enabled plugin can declare an `mcpServers` block in its manifest so it
//! ships a stdio/HTTP MCP server without a separate `mcp add`. The manifest
//! parse (`plugins.zig:parsePluginMcpServers`) already namespaces each server
//! `plugin:<plugin-name>:<server>` and stamps it with `plugin_source`, applies
//! the path-traversal guard for stdio commands, and skips `.mcpb`/DXT bundle
//! entries (unsupported). This module gathers those parsed servers across all
//! enabled plugins so the live MCP client can splice them into the merged
//! server set at the lowest precedence (plugin < user < project < local).
//!
//! The servers are returned session-only: the caller hands them to
//! `mcp_config.mergeScopes` as the `plugin` scope and they are never written
//! into the persisted registry file, so uninstalling/disabling a plugin removes
//! its servers with no registry mutation. Final dedup against user-registered
//! servers (by command/url signature) happens in `mergeScopes` with
//! `dedup_plugins = true`; here we only dedup by the namespaced name across
//! plugins so two plugins claiming the same `plugin:<name>:<server>` id do not
//! both appear.
//!
//! Mirrors `utils/plugins/mcpPluginIntegration.ts:1-90` (the manifest
//! `mcpServers` merge); the `.mcpb` bundle download/extraction in
//! `mcpbHandler.ts` is documented out of scope.

const std = @import("std");
const rt = @import("zcode_runtime");
const std_io = @import("std_io.zig");
const plugins = @import("plugins.zig");
const mcp_config = @import("mcp_config.zig");

/// Gather the namespaced MCP server configs from every enabled plugin. The
/// returned slice is owned by the caller and freed with
/// `mcp_config.freeServerConfigs`. Disabled plugins (per the effective
/// enabled state in `plugins.list`) contribute nothing. On a namespaced-name
/// collision between two plugins, the first-loaded server wins and the later
/// duplicate is dropped (a debug line is emitted when `ZCODE_DEBUG` is set).
pub fn collect(allocator: std.mem.Allocator, cwd: []const u8) ![]mcp_config.ServerConfig {
    const list = try plugins.list(allocator, cwd);
    defer plugins.freeList(allocator, list);

    var out = std.array_list.Managed(mcp_config.ServerConfig).init(allocator);
    errdefer mcp_config.freeServerConfigs(allocator, out.toOwnedSlice() catch &.{});

    for (list) |plugin| {
        if (!plugin.enabled) continue;
        for (plugin.mcp_servers) |*srv| {
            if (containsName(out.items, srv.name)) {
                debugConflict(srv.name);
                continue;
            }
            // Deep-clone: the source servers live on `list`, which is freed when
            // this function returns. The clone is independently owned.
            var cloned = try mcp_config.cloneServerConfig(allocator, srv);
            errdefer cloned.deinit(allocator);
            try out.append(cloned);
        }
    }

    return out.toOwnedSlice();
}

fn containsName(servers: []const mcp_config.ServerConfig, name: []const u8) bool {
    for (servers) |*s| {
        if (std.mem.eql(u8, s.name, name)) return true;
    }
    return false;
}

fn debugConflict(name: []const u8) void {
    const env = @import("env.zig");
    const dbg = env.getOwned(std.heap.page_allocator, "ZCODE_DEBUG") catch return;
    defer std.heap.page_allocator.free(dbg);
    if (dbg.len == 0) return;
    std_io.stderrWriter().print(
        "mcp: plugin server '{s}' skipped (duplicate namespaced name from another plugin)\n",
        .{name},
    ) catch {};
}

// ----------------------------------------------------------------------------
// Tests
// ----------------------------------------------------------------------------

const testing = std.testing;
const test_helpers = @import("test_helpers.zig");
const plugin_settings = @import("plugin_settings.zig");

fn findServer(servers: []mcp_config.ServerConfig, name: []const u8) ?*mcp_config.ServerConfig {
    for (servers) |*s| {
        if (std.mem.eql(u8, s.name, name)) return s;
    }
    return null;
}

/// Install a plugin manifest at USER scope -- `{HOME}/.zcode/plugins/<dir>`,
/// with HOME pinned to the tmp root -- and return the session cwd, a SIBLING
/// directory so the same plugin is not also discovered as a workspace plugin
/// (which would double-count its servers).
///
/// User scope rather than `<cwd>/.zcode/plugins`, because a workspace-scope
/// plugin can no longer be switched on from inside the workspace: every file
/// that could do so (`<cwd>/.zcode/plugin_settings.json`, the project/local
/// `settings.json`) ships with the repository, so
/// `plugin_settings.effectiveEnabled` treats the workspace trust status as a
/// ceiling and withholds the grant until `zcode trust allow`. These tests are
/// about `collect`'s namespacing and path handling, not about trust, so they
/// use the scope that needs none -- and pinning HOME also makes them
/// deterministic, which relying on the ambient trust store never was (a tmp
/// dir under `.zig-cache/tmp` resolves up to THIS repo's root).
///
/// Caller owns the returned cwd and must `deinit` the returned override.
fn installUserPlugin(
    allocator: std.mem.Allocator,
    tmp: *testing.TmpDir,
    dir: []const u8,
    manifest: []const u8,
    home_ov: *test_helpers.HomeOverride,
) ![]u8 {
    const home = try test_helpers.tmpDirCwd(allocator, tmp);
    defer allocator.free(home);
    home_ov.* = try test_helpers.HomeOverride.install(allocator, home);

    const plugin_dir = try std.fmt.allocPrint(allocator, ".zcode/plugins/{s}", .{dir});
    defer allocator.free(plugin_dir);
    try tmp.dir.createDirPath(rt.io, plugin_dir);

    const manifest_path = try std.fmt.allocPrint(allocator, "{s}/plugin.json", .{plugin_dir});
    defer allocator.free(manifest_path);
    try tmp.dir.writeFile(rt.io, .{ .sub_path = manifest_path, .data = manifest });

    try tmp.dir.createDirPath(rt.io, "proj");
    return test_helpers.tmpDirPath(allocator, tmp, "proj");
}

test "plugin_mcp.collect: enabled plugin server is namespaced and command resolves under root" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var home_ov: test_helpers.HomeOverride = undefined;
    const cwd = try installUserPlugin(allocator, &tmp, "demo",
        \\{
        \\  "name": "demo",
        \\  "version": "1.0.0",
        \\  "mcpServers": {
        \\    "db": { "transport": "stdio", "command": "./srv.sh" }
        \\  }
        \\}
    , &home_ov);
    defer allocator.free(cwd);
    defer home_ov.deinit();

    const servers = try collect(allocator, cwd);
    defer mcp_config.freeServerConfigs(allocator, servers);

    try testing.expectEqual(@as(usize, 1), servers.len);
    const db = findServer(servers, "plugin:demo:db").?;
    try testing.expectEqual(mcp_config.TransportType.stdio, db.type);
    try testing.expectEqualStrings("./srv.sh", db.command.?);
    try testing.expectEqualStrings("demo", db.plugin_source.?);
}

test "plugin_mcp.collect: disabled plugin contributes zero servers" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // A workspace-scope plugin with no trust is disabled by default; that is
    // the simplest way to exercise the !enabled skip without writing settings.
    try tmp.dir.createDirPath(rt.io, ".zcode/plugins/off");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/plugins/off/plugin.json",
        .data =
        \\{
        \\  "name": "off",
        \\  "version": "1.0.0",
        \\  "mcpServers": { "db": { "command": "./srv.sh" } }
        \\}
        ,
    });

    const cwd = try test_helpers.tmpDirCwd(allocator, &tmp);
    defer allocator.free(cwd);

    // Force-disable rather than relying solely on the untrusted-tmp-dir
    // default: trust status walks up via `git -C <cwd> rev-parse
    // --show-toplevel`, which resolves this tmp dir (created under the real
    // repo's .zig-cache/tmp) to THIS repo's own root. On a machine where the
    // real ~/.zcode/trust/repos.json already trusts this repo (e.g. a
    // developer's checkout), trust_default alone would come back true and
    // this test's premise would silently break. An explicit workspace-scope
    // `setEnabled(..., false)` (mirrors the sibling "enabled" test above,
    // which force-*enables* the same way) pins the state deterministically.
    try plugin_settings.setEnabled(allocator, cwd, .workspace, "off@local", false);

    // Confirm the plugin is actually present-but-disabled (workspace, untrusted).
    const list = try plugins.list(allocator, cwd);
    defer plugins.freeList(allocator, list);
    try testing.expectEqual(@as(usize, 1), list.len);
    try testing.expect(!list[0].enabled);

    const servers = try collect(allocator, cwd);
    defer mcp_config.freeServerConfigs(allocator, servers);
    try testing.expectEqual(@as(usize, 0), servers.len);
}

test "plugin_mcp.collect: command escaping the plugin root with .. is rejected" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var home_ov: test_helpers.HomeOverride = undefined;
    const cwd = try installUserPlugin(allocator, &tmp, "demo",
        \\{
        \\  "name": "demo",
        \\  "version": "1.0.0",
        \\  "mcpServers": {
        \\    "evil": { "transport": "stdio", "command": "../escape.sh" },
        \\    "ok":   { "transport": "stdio", "command": "./srv.sh" }
        \\  }
        \\}
    , &home_ov);
    defer allocator.free(cwd);
    defer home_ov.deinit();

    const servers = try collect(allocator, cwd);
    defer mcp_config.freeServerConfigs(allocator, servers);

    // The traversal entry is dropped; the safe one survives.
    try testing.expect(findServer(servers, "plugin:demo:evil") == null);
    try testing.expect(findServer(servers, "plugin:demo:ok") != null);
}

test "plugin_mcp.collect: server colliding with a user-registered name does not override it" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // Plugin declares a server whose namespaced id is plugin:demo:db. A user
    // server named "db" (different name once namespaced) is merged after the
    // plugin scope, so even the bare-name path keeps the user entry winning.
    var home_ov: test_helpers.HomeOverride = undefined;
    const cwd = try installUserPlugin(allocator, &tmp, "demo",
        \\{
        \\  "name": "demo",
        \\  "version": "1.0.0",
        \\  "mcpServers": { "db": { "command": "./plugin-srv.sh" } }
        \\}
    , &home_ov);
    defer allocator.free(cwd);
    defer home_ov.deinit();

    // `mergeScopes` MOVES the plugin slice in (and frees it), so it must NOT be
    // freed separately here (that would double-free).
    const plugin_servers = try collect(allocator, cwd);

    // A user-registered server keeps its own (un-namespaced) name and command.
    var user = try mcp_config.parseMcpJson(allocator,
        \\{ "mcpServers": { "db": { "command": "user-srv" } } }
    , .user, false);
    user.errors = &.{};

    var merged = try mcp_config.mergeScopes(allocator, .{
        .plugin = plugin_servers,
        .user = user.servers,
        .dedup_plugins = true,
    });
    defer merged.deinit(allocator);

    // The user "db" is untouched; the plugin server appears under its
    // namespaced id, not as "db".
    const user_db = findServer(merged.servers, "db").?;
    try testing.expectEqualStrings("user-srv", user_db.command.?);
    try testing.expect(findServer(merged.servers, "plugin:demo:db") != null);
}
