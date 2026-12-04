const std = @import("std");
const std_io = @import("../core/std_io.zig");
const rt = @import("zcode_runtime");
const clock = @import("../core/clock.zig");
const builtin = @import("builtin");

pub const EditResult = struct {
    text: []u8,
    editor: []u8,

    pub fn deinit(self: *EditResult, allocator: std.mem.Allocator) void {
        allocator.free(self.text);
        allocator.free(self.editor);
    }
};

pub fn editPromptInExternalEditor(allocator: std.mem.Allocator, initial_text: []const u8) !EditResult {
    const editor = pickEditor();

    var path: ?[]u8 = null;
    var attempt: usize = 0;
    while (attempt < 4 and path == null) : (attempt += 1) {
        const candidate = try promptDraftPath(allocator, attempt);
        errdefer allocator.free(candidate);

        if (std.Io.Dir.cwd().createFile(rt.io, candidate, .{ .exclusive = true, .permissions = std.Io.File.Permissions.fromMode(0o600) })) |file| {
            defer file.close(rt.io);
            try file.writeStreamingAll(rt.io, initial_text);
            path = candidate;
        } else |err| switch (err) {
            error.PathAlreadyExists => allocator.free(candidate),
            else => return err,
        }
    }

    const temp_path = path orelse return error.FileNotFound;
    defer {
        std.Io.Dir.cwd().deleteFile(rt.io, temp_path) catch {};
        allocator.free(temp_path);
    }

    const shell_command = try buildShellCommand(allocator, editor, temp_path);
    defer allocator.free(shell_command);

    const result = try std.process.run(allocator, rt.io, .{
        .argv = &.{ "/bin/sh", "-lc", shell_command },
        .stdout_limit = .limited(16 * 1024),
        .stderr_limit = .limited(16 * 1024),
    });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    switch (result.term) {
        .exited => |code| if (code != 0) return error.ExternalEditorFailed,
        else => return error.ExternalEditorFailed,
    }

    return .{
        .text = try std.Io.Dir.cwd().readFileAlloc(rt.io, temp_path, allocator, .limited(1_048_576)),
        .editor = try allocator.dupe(u8, editor),
    };
}

/// Where one attempt at the editor draft goes: under `claude-<uid>`, the
/// directory the startup gate in `core/temp_dir.zig` safety-checks, rather
/// than the shared temp root beside it. A prompt draft is the user's own text
/// on its way to the model, so it has no business being world-readable, and
/// `exclusive = true` on the create means the name has to stay unguessable:
/// another local user who can plant the file first turns a draft into a
/// four-attempt failure.
fn promptDraftPath(allocator: std.mem.Allocator, attempt: usize) ![]u8 {
    const tmp_dir = try @import("../core/temp_dir.zig").ensurePrivateDir(allocator);
    defer allocator.free(tmp_dir);
    return std.fmt.allocPrint(
        allocator,
        "{s}/zcode-prompt-{d}-{d}-{d}.md",
        .{
            tmp_dir,
            if (builtin.os.tag == .linux) @as(i32, @intCast(std.os.linux.getpid())) else std.c.getpid(),
            clock.nowNanos(),
            attempt,
        },
    );
}

fn pickEditor() []const u8 {
    if (@import("../core/env.zig").getenv("VISUAL")) |value| {
        if (value.len > 0) return value;
    }
    if (@import("../core/env.zig").getenv("EDITOR")) |value| {
        if (value.len > 0) return value;
    }
    return "vi";
}

fn buildShellCommand(allocator: std.mem.Allocator, editor: []const u8, path: []const u8) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();

    try out.appendSlice(editor);
    try out.append(' ');
    try appendSingleQuoted(&out, path);
    return out.toOwnedSlice();
}

fn appendSingleQuoted(out: *std_io.StringBuilder, text: []const u8) !void {
    try out.append('\'');
    for (text) |ch| {
        if (ch == '\'') {
            try out.appendSlice("'\"'\"'");
        } else {
            try out.append(ch);
        }
    }
    try out.append('\'');
}

const testing = std.testing;

test "build shell command quotes prompt path" {
    const allocator = testing.allocator;
    const command = try buildShellCommand(allocator, "vim", "/tmp/has space/it's.md");
    defer allocator.free(command);
    try testing.expectEqualStrings("vim '/tmp/has space/it'\"'\"'s.md'", command);
}

test "the prompt draft lands in the temp directory startup checked" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = testing.allocator;
    const temp_dir = @import("../core/temp_dir.zig");
    const env = @import("../core/env.zig");
    env.clearOverrides();
    defer env.clearOverrides();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_cwd = try @import("../core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(tmp_cwd);
    try env.setOverride("CLAUDE_CODE_TMPDIR", tmp_cwd);

    const path = try promptDraftPath(allocator, 0);
    defer allocator.free(path);

    const checked = try temp_dir.privateDirPath(allocator);
    defer allocator.free(checked);
    try testing.expect(std.mem.startsWith(u8, path, checked));
    try testing.expect(std.mem.startsWith(u8, std.fs.path.basename(path), "zcode-prompt-"));
}
