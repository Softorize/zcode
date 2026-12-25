const std = @import("std");
const rt = @import("zcode_runtime");
const clock = @import("clock.zig");
const std_io = @import("std_io.zig");
const display_safe = @import("display_safe.zig");
const paths = @import("paths.zig");
const repo_root = @import("repo_root.zig");
const state_file = @import("state_file.zig");

pub const TrustSource = enum {
    none,
    user_store,
    workspace_marker,
};

pub const TrustStatus = struct {
    trusted: bool,
    source: TrustSource,
    root_path: []u8,

    pub fn deinit(self: *TrustStatus, allocator: std.mem.Allocator) void {
        allocator.free(self.root_path);
    }
};

/// Bumped by every in-process mutation of the store. `status()` costs a
/// `git rev-parse` fork plus a file read, so `core/workspace_trust.zig` caches
/// its answer for the process; this counter is the token that tells a cached
/// answer apart from one taken before an `allow`/`revoke` in the same run.
/// Nothing else may depend on its value, only on the fact that it changes.
var mutation_epoch: u64 = 0;

pub fn mutationEpoch() u64 {
    return mutation_epoch;
}

pub fn status(allocator: std.mem.Allocator, cwd: []const u8) !TrustStatus {
    const root = try projectRoot(allocator, cwd);
    errdefer allocator.free(root);

    // NOTE: we deliberately do NOT consult the workspace marker
    // (`<root>/.zcode/trusted`) as a trust oracle here. A file committed
    // into a cloned repository could otherwise flip `trusted=true` on
    // first access, turning repo-clone into auto-trust. The user store
    // (`~/.config/zcode/trust/repos.json`) is the sole authoritative
    // source of trust. The workspace marker is kept writable for
    // downstream tools that may still check it, but it can only confirm
    // a decision the user already made via `zcode trust allow`.
    const entries = try loadEntriesForRoot(allocator, null);
    defer freeEntries(allocator, entries);
    for (entries) |entry| {
        if (pathContains(entry, root)) {
            return .{
                .trusted = true,
                .source = .user_store,
                .root_path = root,
            };
        }
    }

    return .{
        .trusted = false,
        .source = .none,
        .root_path = root,
    };
}

/// One `allow` or `revoke` applied to the store's CURRENT contents, under the
/// store lock (`state_file.update`). Before OPS-05 both read the store, edited
/// a private copy and renamed it over the file without a lock, so 16 parallel
/// `trust allow` runs kept anywhere from 1 to 15 of their 16 roots.
const TrustEdit = struct {
    root: []const u8,
    store_path: []const u8,
    add: bool,
    /// allow: the root was already present. revoke: the root was removed.
    hit: *bool,

    fn modify(e: TrustEdit, a: std.mem.Allocator, current: ?[]const u8) anyerror!?[]u8 {
        const entries = try parseEntries(a, current orelse return if (e.add) try serializeEntries(a, &.{e.root}) else null, e.store_path);
        defer freeEntries(a, entries);

        var updated = std.array_list.Managed([]const u8).init(a);
        defer updated.deinit();
        for (entries) |entry| {
            if (std.mem.eql(u8, entry, e.root)) {
                e.hit.* = true;
                if (!e.add) continue;
            }
            try updated.append(entry);
        }
        if (e.add) {
            if (!e.hit.*) try updated.append(e.root);
        } else if (!e.hit.*) {
            return null;
        }
        return try serializeEntries(a, updated.items);
    }
};

fn editStore(allocator: std.mem.Allocator, root: []const u8, add: bool, hit: *bool) !void {
    const store_path = try userTrustStorePath(allocator);
    defer allocator.free(store_path);
    // `.replace`: a symlink at the store path is never followed -- not when
    // reading (see `loadEntriesForRoot`) and not when writing.
    try state_file.update(allocator, store_path, .{ .create_mode = 0o600, .max_bytes = 512 * 1024, .symlink = .replace }, TrustEdit{
        .root = root,
        .store_path = store_path,
        .add = add,
        .hit = hit,
    }, TrustEdit.modify);
}

pub fn allow(allocator: std.mem.Allocator, cwd: []const u8, target: ?[]const u8) ![]u8 {
    const root = try targetRoot(allocator, cwd, target);
    defer allocator.free(root);

    var already_present = false;
    try editStore(allocator, root, true, &already_present);
    mutation_epoch +%= 1;
    try writeWorkspaceMarker(allocator, root);

    return std.fmt.allocPrint(allocator, "trusted repo: {s}", .{root});
}

pub fn revoke(allocator: std.mem.Allocator, cwd: []const u8, target: ?[]const u8) ![]u8 {
    const root = try targetRoot(allocator, cwd, target);
    defer allocator.free(root);

    var removed = false;
    try editStore(allocator, root, false, &removed);
    if (!removed) {
        // Nothing was trusted for this root - tell the caller so the
        // CLI can exit 1 for parity with `mcp remove`,
        // `plugins uninstall`, `commands uninstall`,
        // `keychain delete`. Also surfaces a typo (e.g. revoking a
        // path that was never granted) instead of reporting success.
        return error.TrustEntryNotFound;
    }
    mutation_epoch +%= 1;
    deleteWorkspaceMarker(allocator, root) catch {};

    return std.fmt.allocPrint(allocator, "revoked repo trust: {s}", .{root});
}

pub fn renderStatus(allocator: std.mem.Allocator, cwd: []const u8) ![]u8 {
    var current = try status(allocator, cwd);
    defer current.deinit(allocator);
    // root_path is filesystem-derived. On POSIX with sane filenames
    // it's always printable, but a path containing a literal newline
    // (legal at the filesystem layer) would corrupt the TSV row.
    const safe_root = try display_safe.sanitize(allocator, current.root_path);
    defer allocator.free(safe_root);
    return std.fmt.allocPrint(
        allocator,
        "trust\ttrusted={}\tsource={s}\troot={s}\n",
        .{ current.trusted, sourceName(current.source), safe_root },
    );
}

pub fn sourceName(source: TrustSource) []const u8 {
    return switch (source) {
        .none => "none",
        .user_store => "user-store",
        .workspace_marker => "workspace-marker",
    };
}

fn targetRoot(allocator: std.mem.Allocator, cwd: []const u8, target: ?[]const u8) ![]u8 {
    if (target) |value| {
        const normalized = try normalizePath(allocator, cwd, value);
        defer allocator.free(normalized);
        return projectRoot(allocator, normalized);
    }
    return projectRoot(allocator, cwd);
}

/// bench-r13: this used to spawn `git rev-parse --show-toplevel` itself, on
/// every call. `status()` calls it, and `plugins.listWithErrors` calls
/// `status()` -- which `hooks.run`, `plugins.run`, `output_styles.list` and
/// `skills.listWithTouched` all reach -- so a single turn asked the same
/// unchanged directory the same question about a dozen times and paid for a
/// child process each time. `core/repo_root.zig` holds the memo and the
/// measurement; the answer, and the fall back to `cwd` when the directory is
/// not in a work tree, are unchanged.
fn projectRoot(allocator: std.mem.Allocator, cwd: []const u8) ![]u8 {
    if (try repo_root.find(allocator, cwd)) |root| {
        defer allocator.free(root);
        return realpathOrSelf(allocator, root);
    }
    return realpathOrSelf(allocator, cwd);
}

fn realpathOrSelf(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    return allocator.dupe(u8, path) catch allocator.dupe(u8, path);
}

fn normalizePath(allocator: std.mem.Allocator, cwd: []const u8, path: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(path)) return allocator.dupe(u8, path);
    return std.fs.path.join(allocator, &.{ cwd, path });
}

fn userTrustStorePath(allocator: std.mem.Allocator) ![]u8 {
    var resolved = try paths.resolve(allocator);
    defer resolved.deinit(allocator);
    return std.fs.path.join(allocator, &.{ resolved.zcode_home, "trust", "repos.json" });
}

fn markerPath(allocator: std.mem.Allocator, root: []const u8) ![]u8 {
    const workspace_dir = try paths.workspaceDirNameAlloc(allocator, root);
    defer allocator.free(workspace_dir);
    return std.fs.path.join(allocator, &.{ root, workspace_dir, "trusted" });
}

fn markerExists(allocator: std.mem.Allocator, root: []const u8) !bool {
    const marker = try markerPath(allocator, root);
    defer allocator.free(marker);
    return fileExists(marker);
}

fn writeWorkspaceMarker(allocator: std.mem.Allocator, root: []const u8) !void {
    const marker = try markerPath(allocator, root);
    defer allocator.free(marker);
    const parent = std.fs.path.dirname(marker) orelse root;
    try paths.ensureDir(parent);

    const file = try std.Io.Dir.cwd().createFile(rt.io, marker, .{ .truncate = true, .permissions = std.Io.File.Permissions.fromMode(0o600) });
    defer file.close(rt.io);
    try file.writeStreamingAll(rt.io, "trusted\n");
    file.setPermissions(rt.io, std.Io.File.Permissions.fromMode(0o600)) catch |err| {
        std.log.warn("trust: chmod failed: {s}", .{@errorName(err)});
    };
}

fn deleteWorkspaceMarker(allocator: std.mem.Allocator, root: []const u8) !void {
    const marker = try markerPath(allocator, root);
    defer allocator.free(marker);
    std.Io.Dir.cwd().deleteFile(rt.io, marker) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

fn loadEntriesForRoot(allocator: std.mem.Allocator, store_path_or_null: ?[]const u8) ![][]u8 {
    const store_path = if (store_path_or_null) |path|
        path
    else
        try userTrustStorePath(allocator);
    defer if (store_path_or_null == null) allocator.free(store_path);

    // Refuse to follow a symlink at the trust store path. A local attacker
    // who can write into `~/.config/zcode/trust/` could otherwise replace
    // `repos.json` with a link to arbitrary JSON elsewhere on disk. On
    // platforms without a lstat path API this is best-effort; a
    // `readLink` success means the path is a symlink and we drop the
    // read rather than silently dereferencing it.
    var link_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (std.Io.Dir.cwd().readLink(rt.io, store_path, &link_buf)) |_| {
        std.log.warn("trust: refusing symlinked trust store at {s}", .{store_path});
        return allocator.alloc([]u8, 0);
    } else |_| {}

    const bytes = std.Io.Dir.cwd().readFileAlloc(rt.io, store_path, allocator, .limited(512 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return allocator.alloc([]u8, 0),
        else => return err,
    };
    defer allocator.free(bytes);
    return parseEntries(allocator, bytes, store_path);
}

/// The trusted roots in a store document. `store_path` only names the file
/// in the error message.
fn parseEntries(allocator: std.mem.Allocator, bytes: []const u8, store_path: []const u8) ![][]u8 {
    // Corrupt trust store used to bubble up `error.SyntaxError`
    // through the agent-runtime envelope, which looked like a
    // provider crash on `zcode trust status`. Before we silently
    // returned an empty list the operator would lose visibility
    // on which workspaces are trusted; we want them to KNOW the
    // file is broken and fix it.
    var parsed = rt.json_safe.parseFromSlice(std.json.Value, allocator, bytes, .{}) catch |err| switch (err) {
        error.SyntaxError, error.UnexpectedToken, error.InvalidCharacter, error.UnexpectedEndOfInput => {
            std_io.stderrWriter().print(
                "error: trust: trust store is not valid JSON ({s}): {s}\n  - Fix or delete the file; a new empty store will be created on next `trust allow`.\n",
                .{ @errorName(err), store_path },
            ) catch {};
            return error.InvalidTrustStore;
        },
        else => return err,
    };
    defer parsed.deinit();

    if (parsed.value != .array) return allocator.alloc([]u8, 0);

    var out = std.array_list.Managed([]u8).init(allocator);
    errdefer {
        for (out.items) |entry| allocator.free(entry);
        out.deinit();
    }

    for (parsed.value.array.items) |item| {
        const path = switch (item) {
            .string => |str| str,
            .object => |obj| blk: {
                const path_value = obj.get("path") orelse continue;
                if (path_value != .string) continue;
                break :blk path_value.string;
            },
            else => continue,
        };
        const owned = try allocator.dupe(u8, path);
        out.append(owned) catch |err| {
            allocator.free(owned);
            return err;
        };
    }

    return out.toOwnedSlice();
}

/// The store document for `entries`. Written atomically, under the store
/// lock, by `state_file.update` (see `editStore`).
fn serializeEntries(allocator: std.mem.Allocator, entries: []const []const u8) ![]u8 {
    var buf = std_io.StringBuilder.init(allocator);
    defer buf.deinit();
    try buf.appendSlice("[\n");
    for (entries, 0..) |entry, idx| {
        if (idx > 0) try buf.appendSlice(",\n");
        try buf.writer().print("  {f}", .{std.json.fmt(.{
            .path = entry,
            .updated_ts = clock.nowSeconds(),
        }, .{})});
    }
    try buf.appendSlice("\n]\n");
    return buf.toOwnedSlice();
}

fn pathContains(parent: []const u8, child: []const u8) bool {
    if (std.mem.eql(u8, parent, child)) return true;
    if (child.len <= parent.len) return false;
    if (!std.mem.startsWith(u8, child, parent)) return false;
    return child[parent.len] == std.fs.path.sep;
}

fn fileExists(path: []const u8) bool {
    std.Io.Dir.cwd().access(rt.io, path, .{}) catch return false;
    return true;
}

fn freeEntries(allocator: std.mem.Allocator, entries: [][]u8) void {
    for (entries) |entry| allocator.free(entry);
    allocator.free(entries);
}

const testing = std.testing;

test "pathContains handles exact and descendant paths" {
    try testing.expect(pathContains("/repo", "/repo"));
    try testing.expect(pathContains("/repo", "/repo/src"));
    try testing.expect(!pathContains("/repo", "/repo-other"));
}

test "renderStatus reports current repo trust" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const rendered = try renderStatus(testing.allocator, cwd);
    defer testing.allocator.free(rendered);

    try testing.expect(std.mem.indexOf(u8, rendered, "trust\ttrusted=") != null);
}

test "pathContains rejects sibling directories with matching prefixes" {
    try testing.expect(!pathContains("/repo", "/repository"));
    try testing.expect(!pathContains("/a/b", "/a/bc"));
    try testing.expect(!pathContains("/a/b", "/a"));
}

test "pathContains requires a path separator at the boundary" {
    // Inputs are expected to be canonical (no trailing slash) --
    // callers always pass realpath outputs. This test locks that
    // contract: /repo matches /repo/src (sep at boundary) but not
    // /repo-other (letter) and not /repository (letter).
    try testing.expect(pathContains("/repo", "/repo/src"));
    try testing.expect(!pathContains("/repo", "/repo-other"));
    try testing.expect(!pathContains("/repo", "/repository"));
}

test "sourceName maps every TrustSource variant" {
    try testing.expectEqualStrings("none", sourceName(.none));
    try testing.expectEqualStrings("user-store", sourceName(.user_store));
    try testing.expectEqualStrings("workspace-marker", sourceName(.workspace_marker));
}

test "normalizePath leaves absolute paths untouched" {
    const abs = try normalizePath(testing.allocator, "/anywhere", "/etc/hosts");
    defer testing.allocator.free(abs);
    try testing.expectEqualStrings("/etc/hosts", abs);
}

test "normalizePath joins relative paths to cwd" {
    const joined = try normalizePath(testing.allocator, "/home/u/work", "sub/dir");
    defer testing.allocator.free(joined);
    try testing.expectEqualStrings("/home/u/work/sub/dir", joined);
}

test "markerExists returns false for a fresh directory with no marker" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    try testing.expect(!try markerExists(testing.allocator, cwd));
}

test "writeWorkspaceMarker + markerExists + deleteWorkspaceMarker round-trip" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    try testing.expect(!try markerExists(testing.allocator, cwd));
    try writeWorkspaceMarker(testing.allocator, cwd);
    try testing.expect(try markerExists(testing.allocator, cwd));

    try deleteWorkspaceMarker(testing.allocator, cwd);
    try testing.expect(!try markerExists(testing.allocator, cwd));

    // Deleting a non-existent marker is idempotent, not an error.
    try deleteWorkspaceMarker(testing.allocator, cwd);
}

fn ops05AllowWorker(dir: []const u8, failures: *std.atomic.Value(u32)) void {
    const msg = allow(std.heap.smp_allocator, dir, null) catch {
        _ = failures.fetchAdd(1, .acq_rel);
        return;
    };
    std.heap.smp_allocator.free(msg);
}

test "OPS-05: concurrent trust allow keeps every root" {
    const test_helpers = @import("test_helpers.zig");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);
    const home = try std.fs.path.join(testing.allocator, &.{ root, "home" });
    defer testing.allocator.free(home);
    var home_override = try test_helpers.HomeOverride.install(testing.allocator, home);
    defer home_override.deinit();

    const n = 8;
    var dirs: [n][]u8 = undefined;
    for (&dirs, 0..) |*d, i| {
        var name_buf: [16]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "repo{d}", .{i});
        try tmp.dir.createDirPath(rt.io, name);
        d.* = try std.fs.path.join(testing.allocator, &.{ root, name });
        // The tmp dir sits inside this checkout, so without a repo of its own
        // every directory would resolve to the same (checkout) root.
        const r = try std.process.run(testing.allocator, rt.io, .{ .argv = &.{ "git", "init", "-q", d.* } });
        testing.allocator.free(r.stdout);
        testing.allocator.free(r.stderr);
    }
    defer for (dirs) |d| testing.allocator.free(d);

    var failures = std.atomic.Value(u32).init(0);
    var threads: [n]std.Thread = undefined;
    for (&threads, 0..) |*t, i| t.* = try std.Thread.spawn(.{}, ops05AllowWorker, .{ dirs[i], &failures });
    for (&threads) |t| t.join();
    try testing.expectEqual(@as(u32, 0), failures.load(.acquire));

    const entries = try loadEntriesForRoot(testing.allocator, null);
    defer freeEntries(testing.allocator, entries);
    try testing.expectEqual(@as(usize, n), entries.len);

    // revoke shares the lock; revoking twice reports the miss.
    const revoked = try revoke(testing.allocator, dirs[0], null);
    testing.allocator.free(revoked);
    try testing.expectError(error.TrustEntryNotFound, revoke(testing.allocator, dirs[0], null));
}
