const std = @import("std");
const std_io = @import("../core/std_io.zig");
const rt = @import("zcode_runtime");
const paths = @import("../core/paths.zig");
const parse_helpers = @import("../core/parse_helpers.zig");
const external_editor = @import("repl_external_editor.zig");

pub const MAX_ITEMS_DEFAULT: usize = 8000;
pub const MAX_PREVIEW_BYTES: usize = 32 * 1024;

pub const Item = struct {
    path: []u8,
};

pub const Data = struct {
    allocator: std.mem.Allocator,
    workspace: []const u8,
    items: []Item,

    pub fn deinit(self: *Data) void {
        for (self.items) |item| self.allocator.free(item.path);
        self.allocator.free(self.items);
    }
};

/// Ranked subset of items whose relative paths match `query` fuzzily,
/// sorted by score (best first). Caller frees the returned slice.
/// When `query` is empty the items are returned in their natural
/// order (git-listed first, then filesystem walk). Scoring uses
/// parse_helpers.fuzzyScore so the Ctrl-P picker, global search, and
/// the inline suggestion overlay all share a single ranking function.
pub fn rankItems(
    allocator: std.mem.Allocator,
    items: []const Item,
    query: []const u8,
    limit: usize,
) ![]Item {
    const Scored = struct { score: i32, item: Item };
    var ranked = std.array_list.Managed(Scored).init(allocator);
    defer ranked.deinit();

    if (query.len == 0) {
        const take = @min(items.len, limit);
        const out = try allocator.alloc(Item, take);
        for (items[0..take], 0..) |it, idx| out[idx] = it;
        return out;
    }

    for (items) |it| {
        if (parse_helpers.fuzzyScore(query, it.path)) |score| {
            try ranked.append(.{ .score = score, .item = it });
        }
    }
    std.sort.pdq(Scored, ranked.items, {}, struct {
        fn lt(_: void, a: Scored, b: Scored) bool {
            if (a.score != b.score) return a.score > b.score;
            return std.mem.lessThan(u8, a.item.path, b.item.path);
        }
    }.lt);

    const take = @min(ranked.items.len, limit);
    const out = try allocator.alloc(Item, take);
    for (ranked.items[0..take], 0..) |s, idx| out[idx] = s.item;
    return out;
}

pub fn buildData(
    allocator: std.mem.Allocator,
    workspace: []const u8,
    max_items: usize,
) !Data {
    const effective_max = if (max_items == 0) MAX_ITEMS_DEFAULT else max_items;
    const git_items = try collectGitItems(allocator, workspace, effective_max);
    if (git_items) |items| {
        return .{
            .allocator = allocator,
            .workspace = workspace,
            .items = items,
        };
    }

    return .{
        .allocator = allocator,
        .workspace = workspace,
        .items = try collectWalkItems(allocator, workspace, effective_max),
    };
}

pub fn loadPreview(
    allocator: std.mem.Allocator,
    workspace: []const u8,
    rel_path: []const u8,
    max_lines: usize,
) ![]u8 {
    const abs_path = try std.fs.path.resolve(allocator, &.{ workspace, rel_path });
    defer allocator.free(abs_path);

    const stat = std.Io.Dir.cwd().statFile(rt.io, abs_path, .{}) catch |err| switch (err) {
        error.FileNotFound,
        error.AccessDenied,
        => return allocator.dupe(u8, "(preview unavailable)"),
        else => return err,
    };
    if (stat.kind != .file) return allocator.dupe(u8, "(preview unavailable)");

    const file = std.Io.Dir.cwd().openFile(rt.io, abs_path, .{}) catch |err| switch (err) {
        error.AccessDenied => return allocator.dupe(u8, "(preview unavailable)"),
        else => return err,
    };
    defer file.close(rt.io);

    const read_len = @min(@as(usize, @intCast(stat.size)), MAX_PREVIEW_BYTES);
    const raw = try allocator.alloc(u8, read_len);
    defer allocator.free(raw);
    const n = try file.readPositionalAll(rt.io, raw, 0);
    const bytes = raw[0..n];

    if (containsBinaryBytes(bytes)) return allocator.dupe(u8, "(binary file)");
    return truncatePreviewText(allocator, bytes, max_lines, stat.size > MAX_PREVIEW_BYTES);
}

pub fn openInEditor(
    allocator: std.mem.Allocator,
    workspace: []const u8,
    rel_path: []const u8,
) !?[]u8 {
    return openInEditorAtLine(allocator, workspace, rel_path, null);
}

/// Open a workspace file in the user's editor, on the terminal (see
/// `repl_external_editor.open`). Returns the transcript line for a file that
/// was opened, or null when the editor failed -- the status line already
/// carries the notice saying what was run and what happened.
pub fn openInEditorAtLine(
    allocator: std.mem.Allocator,
    workspace: []const u8,
    rel_path: []const u8,
    line: ?usize,
) !?[]u8 {
    const abs_path = try std.fs.path.resolve(allocator, &.{ workspace, rel_path });
    defer allocator.free(abs_path);

    const editor = external_editor.pickEditor();
    const outcome = external_editor.open(allocator, .{ .editor = editor, .path = abs_path, .line = line });
    if (!outcome.ok()) return null;

    if (line) |line_no| {
        return try allocator.print("opened {s}:{d} in {s}", .{ rel_path, line_no, external_editor.displayName(editor) });
    }
    return try allocator.print("opened {s} in {s}", .{ rel_path, external_editor.displayName(editor) });
}

fn collectGitItems(
    allocator: std.mem.Allocator,
    workspace: []const u8,
    max_items: usize,
) !?[]Item {
    const argv = [_][]const u8{
        "git",
        "-C",
        workspace,
        "ls-files",
        "--cached",
        "--others",
        "--exclude-standard",
    };
    const result = std.process.run(allocator, rt.io, .{
        .argv = &argv,
        .stdout_limit = .limited(4 * 1024 * 1024),
        .stderr_limit = .limited(4 * 1024 * 1024),
    }) catch return null;
    defer allocator.free(result.stderr);

    switch (result.term) {
        .exited => |code| {
            if (code != 0) {
                allocator.free(result.stdout);
                return null;
            }
        },
        else => {
            allocator.free(result.stdout);
            return null;
        },
    }

    const ignore_patterns = loadIgnorePatterns(allocator, workspace);
    defer freeIgnorePatterns(allocator, ignore_patterns);

    var out = std.array_list.Managed(Item).init(allocator);
    errdefer {
        for (out.items) |item| allocator.free(item.path);
        out.deinit();
    }

    var seen = std.StringHashMap(void).init(allocator);
    defer seen.deinit();

    var lines = std.mem.splitScalar(u8, result.stdout, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line.len == 0) continue;
        if (matchesIgnorePatterns(line, ignore_patterns)) continue;
        if (seen.contains(line)) continue;

        const owned = try allocator.dupe(u8, line);
        {
            // Only until `out` owns it: after the append, `out`'s errdefer
            // frees it, and this one freed it a second time when `seen.put`
            // failed.
            errdefer allocator.free(owned);
            try out.append(.{ .path = owned });
        }
        try seen.put(owned, {});
        if (out.items.len >= max_items) break;
    }

    allocator.free(result.stdout);
    sortItems(out.items);
    return try out.toOwnedSlice();
}

fn collectWalkItems(
    allocator: std.mem.Allocator,
    workspace: []const u8,
    max_items: usize,
) ![]Item {
    const ignore_patterns = loadIgnorePatterns(allocator, workspace);
    defer freeIgnorePatterns(allocator, ignore_patterns);

    var out = std.array_list.Managed(Item).init(allocator);
    errdefer {
        for (out.items) |item| allocator.free(item.path);
        out.deinit();
    }

    var stack = std.array_list.Managed([]u8).init(allocator);
    defer {
        for (stack.items) |entry| allocator.free(entry);
        stack.deinit();
    }
    try stack.append(try allocator.dupe(u8, ""));

    while (stack.items.len > 0) {
        const rel_dir = stack.items[stack.items.len - 1];
        _ = stack.pop();
        defer allocator.free(rel_dir);

        const dir_path = if (rel_dir.len == 0)
            try allocator.dupe(u8, workspace)
        else
            try std.fs.path.join(allocator, &.{ workspace, rel_dir });
        defer allocator.free(dir_path);

        var dir = std.Io.Dir.cwd().openDir(rt.io, dir_path, .{ .iterate = true }) catch continue;
        defer dir.close(rt.io);

        var it = dir.iterate();
        while (try it.next(rt.io)) |entry| {
            if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;

            const rel_path = if (rel_dir.len == 0)
                try allocator.dupe(u8, entry.name)
            else
                try std.fs.path.join(allocator, &.{ rel_dir, entry.name });

            const normalized = if (std.fs.path.sep == '/')
                rel_path
            else
                try normalizeSeparatorsAlloc(allocator, rel_path);
            defer if (normalized.ptr != rel_path.ptr) allocator.free(normalized);

            switch (entry.kind) {
                .directory => {
                    if (shouldSkipDirectory(entry.name, normalized)) {
                        allocator.free(rel_path);
                        continue;
                    }
                    try stack.append(rel_path);
                },
                .file, .sym_link => {
                    if (matchesIgnorePatterns(normalized, ignore_patterns)) {
                        allocator.free(rel_path);
                        continue;
                    }
                    if (std.fs.path.sep == '/') {
                        try out.append(.{ .path = rel_path });
                    } else {
                        const owned = try allocator.dupe(u8, normalized);
                        allocator.free(rel_path);
                        try out.append(.{ .path = owned });
                    }
                    if (out.items.len >= max_items) {
                        sortItems(out.items);
                        return try out.toOwnedSlice();
                    }
                },
                else => allocator.free(rel_path),
            }
        }
    }

    sortItems(out.items);
    return try out.toOwnedSlice();
}

fn sortItems(items: []Item) void {
    std.mem.sort(Item, items, {}, struct {
        fn lessThan(_: void, a: Item, b: Item) bool {
            return std.mem.lessThan(u8, a.path, b.path);
        }
    }.lessThan);
}

fn loadIgnorePatterns(allocator: std.mem.Allocator, workspace: []const u8) [][]u8 {
    const ignore_path = paths.workspaceIgnorePath(allocator, workspace) catch return allocator.alloc([]u8, 0) catch unreachable;
    defer allocator.free(ignore_path);

    const content = std.Io.Dir.cwd().readFileAlloc(rt.io, ignore_path, allocator, .limited(64 * 1024)) catch return allocator.alloc([]u8, 0) catch unreachable;
    defer allocator.free(content);

    var out = std.array_list.Managed([]u8).init(allocator);
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        out.append(allocator.dupe(u8, line) catch continue) catch continue;
    }
    return out.toOwnedSlice() catch allocator.alloc([]u8, 0) catch unreachable;
}

fn freeIgnorePatterns(allocator: std.mem.Allocator, patterns: [][]u8) void {
    for (patterns) |pattern| allocator.free(pattern);
    allocator.free(patterns);
}

fn matchesIgnorePatterns(path: []const u8, patterns: []const []const u8) bool {
    // zcode's own trust marker is not a project file to offer.
    if (std.mem.eql(u8, path, ".zcode/trusted")) return true;
    for (patterns) |pattern| {
        if (matchIgnoreGlob(path, pattern)) return true;
    }
    return false;
}

fn matchIgnoreGlob(path: []const u8, pattern: []const u8) bool {
    if (pattern.len > 0 and pattern[pattern.len - 1] == '/') {
        if (std.mem.startsWith(u8, path, pattern)) return true;
        var buf: [1024]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&buf);
        const search = std.fmt.allocPrint(fba.allocator(), "/{s}", .{pattern}) catch return false;
        return std.mem.indexOf(u8, path, search) != null;
    }

    if (pattern.len > 2 and pattern[0] == '*' and pattern[1] == '.') {
        return std.mem.endsWith(u8, path, pattern[1..]);
    }

    if (std.mem.indexOfScalar(u8, pattern, '/') == null) {
        const basename = if (std.mem.lastIndexOfScalar(u8, path, '/')) |idx|
            path[idx + 1 ..]
        else
            path;
        return std.mem.eql(u8, basename, pattern);
    }

    return std.mem.eql(u8, path, pattern);
}

fn shouldSkipDirectory(name: []const u8, rel_path: []const u8) bool {
    if (std.mem.eql(u8, name, ".git")) return true;
    if (std.mem.eql(u8, name, "node_modules")) return true;
    if (std.mem.eql(u8, name, "zig-cache")) return true;
    if (std.mem.eql(u8, name, ".zig-cache")) return true;
    if (std.mem.eql(u8, name, ".zcode")) return true;
    if (std.mem.eql(u8, rel_path, ".git")) return true;
    return false;
}

fn normalizeSeparatorsAlloc(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    const out = try allocator.dupe(u8, input);
    for (out) |*ch| {
        if (ch.* == '\\') ch.* = '/';
    }
    return out;
}

fn containsBinaryBytes(bytes: []const u8) bool {
    const scan_len = @min(bytes.len, 4096);
    for (bytes[0..scan_len]) |b| {
        if (b == 0) return true;
    }
    return false;
}

fn truncatePreviewText(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    max_lines: usize,
    truncated_bytes: bool,
) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();

    var line_count: usize = 0;
    var last_was_space = false;
    var consumed: usize = 0;
    for (bytes) |ch| {
        if (line_count >= max_lines) break;
        consumed += 1;

        switch (ch) {
            '\r' => {},
            '\n' => {
                try out.append('\n');
                line_count += 1;
                last_was_space = false;
            },
            '\t' => {
                try out.appendSlice("    ");
                last_was_space = false;
            },
            else => {
                if (ch < 0x20 or ch == 0x7f) {
                    if (!last_was_space) {
                        try out.append(' ');
                        last_was_space = true;
                    }
                    continue;
                }
                try out.append(ch);
                last_was_space = ch == ' ';
            },
        }
    }

    const had_more_content = consumed < bytes.len;
    if (had_more_content or truncated_bytes) {
        if (out.items().len > 0 and out.items()[out.items().len - 1] != '\n') try out.append('\n');
        try out.appendSlice("...");
    }

    return try out.toOwnedSlice();
}

const testing = std.testing;

test "matchIgnoreGlob handles extension and basename patterns" {
    try testing.expect(matchIgnoreGlob("src/main.zig", "*.zig"));
    try testing.expect(matchIgnoreGlob("foo/bar/.env", ".env"));
    try testing.expect(!matchIgnoreGlob("src/main.ts", "*.zig"));
}

test "truncatePreviewText preserves line boundaries" {
    const preview = try truncatePreviewText(testing.allocator, "one\ntwo\nthree\n", 2, false);
    defer testing.allocator.free(preview);
    try testing.expectEqualStrings("one\ntwo\n...", preview);
}

test "containsBinaryBytes detects nul" {
    try testing.expect(containsBinaryBytes("abc\x00def"));
    try testing.expect(!containsBinaryBytes("plain text"));
}

test "opening a file reports where it went, and a failed editor reports nothing here" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const env = @import("../core/env.zig");
    env.clearOverrides();
    defer env.clearOverrides();

    try env.setOverride("VISUAL", "true");
    const opened = (try openInEditorAtLine(testing.allocator, "/tmp", "src/main.zig", 17)).?;
    defer testing.allocator.free(opened);
    try testing.expectEqualStrings("opened src/main.zig:17 in true", opened);

    // The failure is the status line's notice (repl_external_editor), not a
    // transcript line.
    try env.setOverride("VISUAL", "false");
    try testing.expect((try openInEditor(testing.allocator, "/tmp", "src/main.zig")) == null);
}

test "zcode's trust marker is never offered as a file" {
    try std.testing.expect(matchesIgnorePatterns(".zcode/trusted", &.{}));
    try std.testing.expect(!matchesIgnorePatterns(".zcode/plans/a.md", &.{}));
    try std.testing.expect(!matchesIgnorePatterns("src/trusted", &.{}));
}
