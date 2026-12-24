const std = @import("std");
const rt = @import("zcode_runtime");
const clock = @import("../core/clock.zig");

pub fn storePastedTextToTempFile(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    const tmp_root = @import("../core/env.zig").getenv("TMPDIR") orelse "/tmp";
    const dir_path = try std.fs.path.join(allocator, &.{ tmp_root, "zcode-pasted-text" });
    // `defer`, not errdefer plus an explicit free: the explicit free left
    // the errdefer armed, so a failed create or write below freed it twice.
    defer allocator.free(dir_path);

    std.Io.Dir.createDirAbsolute(rt.io, dir_path, std.Io.Dir.Permissions.fromMode(0o700)) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };

    const ts = clock.nowMillis();
    const file_path = try std.fmt.allocPrint(allocator, "{s}/paste-{d}-{x}.txt", .{ dir_path, ts, @import("../core/rng.zig").int(u32) });
    errdefer allocator.free(file_path);

    // Exclusive and private: the directory may be a shared /tmp one, and a
    // predictable name opened with truncate followed a planted symlink.
    var file = try std.Io.Dir.createFileAbsolute(rt.io, file_path, .{
        .exclusive = true,
        .permissions = std.Io.File.Permissions.fromMode(0o600),
    });
    defer file.close(rt.io);
    try file.writeStreamingAll(rt.io, text);
    return file_path;
}

const testing = std.testing;

test "storePastedTextToTempFile writes the pasted text to disk" {
    const path = try storePastedTextToTempFile(testing.allocator, "alpha\nbeta\n");
    defer testing.allocator.free(path);
    defer std.Io.Dir.deleteFileAbsolute(rt.io, path) catch {};

    const data = try std.Io.Dir.openFileAbsolute(rt.io, path, .{});
    defer data.close(rt.io);
    const bytes = try data.readToEndAlloc(testing.allocator, 1024);
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings("alpha\nbeta\n", bytes);
}

test "a failed paste-file create does not free the directory path twice" {
    const env = @import("../core/env.zig");
    defer env.clearOverrides();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);
    // `zcode-pasted-text` exists as a FILE, so the create inside it fails.
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "zcode-pasted-text", .data = "" });
    try env.setOverride("TMPDIR", root);
    try testing.expectError(error.NotDir, storePastedTextToTempFile(testing.allocator, "x"));
}
