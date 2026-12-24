const std = @import("std");
const rng = @import("rng.zig");
const std_io = @import("std_io.zig");
const rt = @import("zcode_runtime");
const clock = @import("clock.zig");
const paths = @import("paths.zig");

pub const DEFAULT_THRESHOLD_BYTES: usize = 64 * 1024;
pub const HISTORY_PREVIEW_BYTES: usize = 12 * 1024;

pub const Artifact = struct {
    id: []u8,
    path: []u8,
    bytes: usize,

    pub fn deinit(self: *Artifact, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        allocator.free(self.path);
    }
};

pub fn writeSessionArtifact(
    allocator: std.mem.Allocator,
    session_id: []const u8,
    tool_name: []const u8,
    output: []const u8,
) !Artifact {
    var resolved = try paths.resolve(allocator);
    defer resolved.deinit(allocator);
    return writeSessionArtifactInDir(allocator, resolved.sessions_dir, session_id, tool_name, output);
}

/// Large tool output is written to disk so the model can read it back with
/// its ordinary file tools (Read, Bash `cat`/`grep`) from the path it is
/// given. That is why these files are NOT sealed with the session key the
/// way transcripts are: an encrypted file would be unreadable to the very
/// tools the path is handed to. They are instead kept
///
///   * in a per-session directory, `<sessions_dir>/<session>.artifacts/`,
///     owner-only (0700), each file 0600, and
///   * for exactly as long as the session: `session delete`, `project
///     purge`, retention and `--no-session-persistence` remove the directory
///     with the transcript (see `session/erase.zig`).
pub fn writeSessionArtifactInDir(
    allocator: std.mem.Allocator,
    sessions_dir: []const u8,
    session_id: []const u8,
    tool_name: []const u8,
    output: []const u8,
) !Artifact {
    const safe_session = try sanitizeSegment(allocator, session_id, "session");
    defer allocator.free(safe_session);
    const safe_tool = try sanitizeSegment(allocator, tool_name, "tool");
    defer allocator.free(safe_tool);

    const artifact_dir = try sessionArtifactDir(allocator, sessions_dir, safe_session);
    defer allocator.free(artifact_dir);
    try ensurePrivateDir(artifact_dir);

    const nonce = rng.int(u32);
    const id = try std.fmt.allocPrint(allocator, "{s}-{d}-{x}", .{ safe_tool, clock.nowSeconds(), nonce });
    errdefer allocator.free(id);
    const filename = try std.fmt.allocPrint(allocator, "{s}.txt", .{id});
    defer allocator.free(filename);
    const path = try std.fs.path.join(allocator, &.{ artifact_dir, filename });
    errdefer allocator.free(path);

    try writeFileAtomic(allocator, path, output);
    return .{
        .id = id,
        .path = path,
        .bytes = output.len,
    };
}

fn sessionArtifactDir(allocator: std.mem.Allocator, sessions_dir: []const u8, safe_session: []const u8) ![]u8 {
    const name = try std.fmt.allocPrint(allocator, "{s}.artifacts", .{safe_session});
    defer allocator.free(name);
    return std.fs.path.join(allocator, &.{ sessions_dir, name });
}

/// Create `dir` and its parents 0700, whatever path it is under: these
/// directories hold full tool output.
fn ensurePrivateDir(dir: []const u8) !void {
    _ = std.Io.Dir.cwd().createDirPathStatus(rt.io, dir, std.Io.File.Permissions.fromMode(0o700)) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
}

// --- the session whose tools are running --------------------------------
//
// The Bash tool spills output past its size cap to a file and hands the
// model the path. The tool never sees a session id, so the session store
// reports the conversation it is appending to here, and the spill lands in
// that session's artifact directory (and is erased with it). Subagent
// transcripts do not report: their tools run on behalf of the session that
// delegated to them.

var active_session_buf: [256]u8 = undefined;
var active_session_len: usize = 0;
var active_session_lock: std.Io.Mutex = .init;

pub fn noteActiveSession(session_id: []const u8) void {
    if (session_id.len == 0 or session_id.len > active_session_buf.len) return;
    active_session_lock.lockUncancelable(rt.io);
    defer active_session_lock.unlock(rt.io);
    if (active_session_len == session_id.len and std.mem.eql(u8, active_session_buf[0..active_session_len], session_id)) return;
    @memcpy(active_session_buf[0..session_id.len], session_id);
    active_session_len = session_id.len;
}

pub fn clearActiveSessionForTest() void {
    active_session_lock.lockUncancelable(rt.io);
    defer active_session_lock.unlock(rt.io);
    active_session_len = 0;
}

/// Where spilled tool output goes: the active session's artifact directory,
/// or `<zcode_home>/tool-results/` when no session has been reported yet.
/// Created 0700. Caller owns the result.
pub fn spillDir(allocator: std.mem.Allocator, zcode_home: []const u8, sessions_dir: []const u8) ![]u8 {
    var id_buf: [256]u8 = undefined;
    const id: []const u8 = blk: {
        active_session_lock.lockUncancelable(rt.io);
        defer active_session_lock.unlock(rt.io);
        @memcpy(id_buf[0..active_session_len], active_session_buf[0..active_session_len]);
        break :blk id_buf[0..active_session_len];
    };
    const dir = if (id.len > 0) blk: {
        const safe = try sanitizeSegment(allocator, id, "session");
        defer allocator.free(safe);
        break :blk try sessionArtifactDir(allocator, sessions_dir, safe);
    } else try std.fs.path.join(allocator, &.{ zcode_home, "tool-results" });
    errdefer allocator.free(dir);
    try ensurePrivateDir(dir);
    return dir;
}

fn sanitizeSegment(allocator: std.mem.Allocator, raw: []const u8, fallback: []const u8) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();

    for (raw) |ch| {
        if (std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.') {
            try out.append(ch);
        } else {
            try out.append('_');
        }
    }

    if (out.items().len == 0) try out.appendSlice(fallback);
    return out.toOwnedSlice();
}

fn writeFileAtomic(allocator: std.mem.Allocator, target: []const u8, bytes: []const u8) !void {
    // Unique and exclusive: never written through a file or link someone
    // else left at the temp name.
    const tmp_path = try std.fmt.allocPrint(allocator, "{s}.{x}.tmp", .{ target, rng.int(u64) });
    defer allocator.free(tmp_path);
    errdefer std.Io.Dir.cwd().deleteFile(rt.io, tmp_path) catch {};

    {
        const file = try std.Io.Dir.cwd().createFile(rt.io, tmp_path, .{ .truncate = true, .exclusive = true, .permissions = std.Io.File.Permissions.fromMode(0o600) });
        defer file.close(rt.io);
        try file.writeStreamingAll(rt.io, bytes);
        file.sync(rt.io) catch {};
    }

    try std.Io.Dir.renameAbsolute(tmp_path, target, rt.io);
}

const testing = std.testing;

test "writeSessionArtifactInDir stores output under session artifact directory" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const sessions_dir = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);

    var artifact = try writeSessionArtifactInDir(testing.allocator, sessions_dir, "session/1", "Bash", "large output");
    defer artifact.deinit(testing.allocator);

    try testing.expect(std.mem.indexOf(u8, artifact.path, "session_1.artifacts") != null);
    try testing.expect(std.mem.indexOf(u8, artifact.id, "Bash-") == 0);
    try testing.expectEqual(@as(usize, "large output".len), artifact.bytes);

    const loaded = try std.Io.Dir.cwd().readFileAlloc(rt.io, artifact.path, testing.allocator, .limited(1024));
    defer testing.allocator.free(loaded);
    try testing.expectEqualStrings("large output", loaded);
}

test "writeSessionArtifactInDir keeps output owner-only: 0700 directory, 0600 file" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);
    const sessions_dir = try std.fs.path.join(testing.allocator, &.{ root, "sessions" });
    defer testing.allocator.free(sessions_dir);

    var artifact = try writeSessionArtifactInDir(testing.allocator, sessions_dir, "s-modes", "Bash", "output");
    defer artifact.deinit(testing.allocator);

    const file_stat = try std.Io.Dir.cwd().statFile(rt.io, artifact.path, .{});
    try testing.expectEqual(@as(std.posix.mode_t, 0o600), file_stat.permissions.toMode() & 0o777);
    const dir_stat = try std.Io.Dir.cwd().statFile(rt.io, std.fs.path.dirname(artifact.path).?, .{});
    try testing.expectEqual(@as(std.posix.mode_t, 0o700), dir_stat.permissions.toMode() & 0o777);
}

test "spillDir follows the session the store last reported" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(home);
    const sessions_dir = try std.fs.path.join(testing.allocator, &.{ home, "sessions" });
    defer testing.allocator.free(sessions_dir);
    defer clearActiveSessionForTest();

    clearActiveSessionForTest();
    const before = try spillDir(testing.allocator, home, sessions_dir);
    defer testing.allocator.free(before);
    try testing.expect(std.mem.endsWith(u8, before, "tool-results"));

    noteActiveSession("abc-123");
    const after = try spillDir(testing.allocator, home, sessions_dir);
    defer testing.allocator.free(after);
    try testing.expect(std.mem.endsWith(u8, after, "sessions/abc-123.artifacts"));
}
