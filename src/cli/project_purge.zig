//! cli-flags-31: `zcode project purge [path]` -- delete all zcode state for
//! a project (path defaults to the current working directory), mirroring
//! the reference's `project purge [path]` ("Delete all Claude Code state for
//! a project (transcripts, tasks, file history, config entry)").
//!
//! What goes:
//!   * the project's own `<path>/.zcode/` directory (workspace config,
//!     permission rules, plans, the trust marker, anything a plugin or skill
//!     wrote there);
//!   * every session recorded for the project in the per-user store -- its
//!     bucket `~/.zcode/projects/<slug>/`, plus legacy flat-layout sessions
//!     whose origin is `path` -- with every trace `session/erase.zig` lists
//!     (sidecars, checkpoints, tool output, notes, cost records, shares);
//!   * the project's lines in the prompt history, and its kairos state.
//! The audit log is not edited (see `session/erase.zig`).

const std = @import("std");
const rt = @import("zcode_runtime");
const std_io = @import("../core/std_io.zig");
const session_store = @import("../session/store.zig");
const session_erase = @import("../session/erase.zig");

/// List every regular file under `dot_zcode_dir` (recursively), relative to
/// it, for `--dry-run` reporting. Returns an empty list when the directory
/// does not exist. Caller frees each string and the outer slice.
fn listFiles(allocator: std.mem.Allocator, dot_zcode_dir: []const u8) ![][]u8 {
    var out: std.array_list.Managed([]u8) = std.array_list.Managed([]u8).init(allocator);
    errdefer {
        for (out.items) |item| allocator.free(item);
        out.deinit();
    }

    var dir = std.Io.Dir.cwd().openDir(rt.io, dot_zcode_dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return out.toOwnedSlice(),
        else => return err,
    };
    defer dir.close(rt.io);

    var walker = try dir.walk(allocator);
    defer walker.deinit();
    while (try walker.next(rt.io)) |entry| {
        if (entry.kind != .file) continue;
        try out.append(try allocator.dupe(u8, entry.path));
    }
    return out.toOwnedSlice();
}

/// The session transcripts recorded for `project` (bucket files), for
/// reporting. Caller frees.
fn countProjectSessions(allocator: std.mem.Allocator, store: *session_store.Store, project: []const u8) usize {
    const bucket = store.projectDirFor(project) catch return 0;
    defer allocator.free(bucket);
    var dir = std.Io.Dir.cwd().openDir(rt.io, bucket, .{ .iterate = true }) catch return 0;
    defer dir.close(rt.io);
    var n: usize = 0;
    var it = dir.iterate();
    while (it.next(rt.io) catch null) |entry| {
        if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".jsonl")) n += 1;
    }
    return n;
}

/// Run `project purge`. `target_path` is the optional `[path]` positional
/// (null = current working directory). `dry_run` lists what would be
/// deleted without touching anything; otherwise deletion proceeds only when
/// `assume_yes` is set (mirroring the reference's confirmation prompt,
/// which zcode's non-interactive CLI cannot render, so `--yes`/`-y` is
/// required instead of an interactive y/n). `store` is the per-user session
/// store; null purges only the project's own `.zcode/`.
pub fn run(
    allocator: std.mem.Allocator,
    store: ?*session_store.Store,
    cwd: []const u8,
    target_path: ?[]const u8,
    dry_run: bool,
    assume_yes: bool,
    writer: anytype,
) !void {
    const raw_path = target_path orelse cwd;
    // Sessions and history record the absolute working directory.
    const path = try std.fs.path.resolve(allocator, &.{ cwd, raw_path });
    defer allocator.free(path);
    const dot_zcode = try std.fs.path.join(allocator, &.{ path, ".zcode" });
    defer allocator.free(dot_zcode);

    const files = try listFiles(allocator, dot_zcode);
    defer {
        for (files) |f| allocator.free(f);
        allocator.free(files);
    }
    const sessions = if (store) |st| countProjectSessions(allocator, st, path) else 0;

    if (files.len == 0 and sessions == 0 and !dry_run and assume_yes and store != null) {
        // Nothing local and no bucket: there may still be prompt-history
        // lines or legacy sessions for the path. Purge those quietly.
        var report: session_erase.Report = .{};
        try session_erase.eraseProject(allocator, store.?, path, &report);
        if (report.sessions == 0 and report.history_entries == 0) {
            try writer.print("no zcode project state found at {s}\n", .{dot_zcode});
        } else {
            try writer.print("removed {d} session(s) and {d} prompt-history line(s) recorded for {s}\n", .{ report.sessions, report.history_entries, path });
        }
        return;
    }
    if (files.len == 0 and sessions == 0) {
        try writer.print("no zcode project state found at {s}\n", .{dot_zcode});
        return;
    }

    if (dry_run) {
        if (files.len > 0) {
            try writer.print("would delete {s}/ ({d} file(s)):\n", .{ dot_zcode, files.len });
            for (files) |f| try writer.print("  {s}/{s}\n", .{ dot_zcode, f });
        }
        if (store != null) {
            try writer.print("would delete {d} session(s) recorded for {s}, with their checkpoints, tool output and prompt-history lines\n", .{ sessions, path });
        }
        return;
    }

    if (!assume_yes) {
        try writer.print(
            "{s}/ contains {d} file(s), and {d} session(s) are recorded for {s}. Re-run with --yes (or -y) to delete, or --dry-run to list them.\n",
            .{ dot_zcode, files.len, sessions, path },
        );
        return;
    }

    if (store) |st| {
        var report: session_erase.Report = .{};
        session_erase.eraseProject(allocator, st, path, &report) catch |err| switch (err) {
            error.SessionsLive => {
                try std_io.stderrWriter().print("error: project purge: {d} session(s) of {s} are open in other zcode processes; close them and re-run.\n", .{ report.spared_live, path });
                return error.SessionLive;
            },
            else => return err,
        };
        try writer.print("removed {d} session(s) and {d} prompt-history line(s) recorded for {s}\n", .{ report.sessions, report.history_entries, path });
    }
    if (files.len > 0) {
        try std.Io.Dir.cwd().deleteTree(rt.io, dot_zcode);
        try writer.print("removed {s}/ ({d} file(s))\n", .{ dot_zcode, files.len });
    }
}

const testing = std.testing;
const test_helpers = @import("../core/test_helpers.zig");

test "run --dry-run lists files without deleting anything" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    const dot_zcode = try std.fs.path.join(alloc, &.{ root, ".zcode" });
    defer alloc.free(dot_zcode);
    try std.Io.Dir.cwd().createDirPath(rt.io, dot_zcode);
    {
        const p = try std.fs.path.join(alloc, &.{ dot_zcode, "config.toml" });
        defer alloc.free(p);
        const f = try std.Io.Dir.cwd().createFile(rt.io, p, .{ .truncate = true });
        f.close(rt.io);
    }

    var out = std_io.StringBuilder.init(alloc);
    defer out.deinit();
    try run(alloc, null, root, null, true, false, out.writer());

    try testing.expect(std.mem.indexOf(u8, out.items(), "would delete") != null);
    try testing.expect(std.mem.indexOf(u8, out.items(), "config.toml") != null);

    // Nothing was actually deleted.
    try std.Io.Dir.cwd().access(rt.io, dot_zcode, .{});
}

test "run without --yes refuses to delete and explains why" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    const dot_zcode = try std.fs.path.join(alloc, &.{ root, ".zcode" });
    defer alloc.free(dot_zcode);
    try std.Io.Dir.cwd().createDirPath(rt.io, dot_zcode);
    {
        const p = try std.fs.path.join(alloc, &.{ dot_zcode, "config.toml" });
        defer alloc.free(p);
        const f = try std.Io.Dir.cwd().createFile(rt.io, p, .{ .truncate = true });
        f.close(rt.io);
    }

    var out = std_io.StringBuilder.init(alloc);
    defer out.deinit();
    try run(alloc, null, root, null, false, false, out.writer());

    try testing.expect(std.mem.indexOf(u8, out.items(), "--yes") != null);
    try std.Io.Dir.cwd().access(rt.io, dot_zcode, .{});
}

test "run --yes deletes the project's .zcode directory" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    const dot_zcode = try std.fs.path.join(alloc, &.{ root, ".zcode" });
    defer alloc.free(dot_zcode);
    try std.Io.Dir.cwd().createDirPath(rt.io, dot_zcode);
    {
        const p = try std.fs.path.join(alloc, &.{ dot_zcode, "config.toml" });
        defer alloc.free(p);
        const f = try std.Io.Dir.cwd().createFile(rt.io, p, .{ .truncate = true });
        f.close(rt.io);
    }

    var out = std_io.StringBuilder.init(alloc);
    defer out.deinit();
    try run(alloc, null, root, null, false, true, out.writer());

    try testing.expect(std.mem.indexOf(u8, out.items(), "removed") != null);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(rt.io, dot_zcode, .{}));
}

test "run on a project with no .zcode state reports that plainly" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var out = std_io.StringBuilder.init(alloc);
    defer out.deinit();
    try run(alloc, null, root, null, false, true, out.writer());

    try testing.expect(std.mem.indexOf(u8, out.items(), "no zcode project state found") != null);
}
