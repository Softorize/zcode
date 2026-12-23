const std = @import("std");
const rt = @import("zcode_runtime");
const clock = @import("../core/clock.zig");
const builtin = @import("builtin");
const external_editor = @import("repl_external_editor.zig");

pub const EditResult = struct {
    /// The saved draft, or null when the editor did not close cleanly: an
    /// editor that fails to start, or exits non-zero (vim's `:cq`, a GUI
    /// editor's window closed with an error), leaves the draft as it was.
    text: ?[]u8,
    editor: []u8,

    pub fn deinit(self: *EditResult, allocator: std.mem.Allocator) void {
        if (self.text) |text| allocator.free(text);
        allocator.free(self.editor);
    }
};

/// Hand the draft to the user's editor on the terminal and read it back once
/// the editor exits. The terminal hand-off, and the status-line notice when
/// the editor fails, are `repl_external_editor.open`'s.
pub fn editPromptInExternalEditor(allocator: std.mem.Allocator, initial_text: []const u8) !EditResult {
    const editor = external_editor.pickEditor();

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

    // The draft is read back the moment the editor returns and then deleted,
    // so a GUI editor that would hand it to a window and return at once is
    // told to wait for the file to close.
    const outcome = external_editor.open(allocator, .{
        .editor = editor,
        .path = temp_path,
        .wait = .until_closed,
        .consequence = "your draft is unchanged",
    });

    const owned_editor = try allocator.dupe(u8, editor);
    errdefer allocator.free(owned_editor);
    const text = if (outcome.ok())
        try std.Io.Dir.cwd().readFileAlloc(rt.io, temp_path, allocator, .limited(1_048_576))
    else
        null;
    return .{ .text = text, .editor = owned_editor };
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

const testing = std.testing;

test "an editor that exits non-zero leaves the draft unchanged; one that closes hands back its edits" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = testing.allocator;
    const env = @import("../core/env.zig");
    env.clearOverrides();
    defer env.clearOverrides();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_cwd = try @import("../core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(tmp_cwd);
    try env.setOverride("CLAUDE_CODE_TMPDIR", tmp_cwd);

    // Edits the file it is handed, then fails: the edit must not come back.
    try env.setOverride("VISUAL", "sh -c 'printf \" and discarded\" >> \"$0\"; exit 1'");
    var failed = try editPromptInExternalEditor(allocator, "typed");
    defer failed.deinit(allocator);
    try testing.expect(failed.text == null);

    try env.setOverride("VISUAL", "sh -c 'printf \" and edited\" >> \"$0\"'");
    var closed = try editPromptInExternalEditor(allocator, "typed");
    defer closed.deinit(allocator);
    try testing.expectEqualStrings("typed and edited", closed.text.?);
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
