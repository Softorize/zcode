//! The documented ceiling on every hook string that reaches the model.
//!
//! From the hooks JSON-output docs: "A hook's `additionalContext`,
//! `systemMessage`, and `initialUserMessage` strings, and its plain stdout, are
//! capped at 10,000 characters", measured per string, and "Over the limit:
//! except for PreCompact stdout, Claude Code saves the output to a file in the
//! session directory. It replaces the output with the file path and a preview of
//! up to the first 2,000 characters." PreCompact's stdout has its own rule --
//! "Claude Code cuts longer output at the cap and appends a marker" -- because
//! that stdout is compaction *instructions*, not context, and a file path in
//! place of them would instruct nothing.
//!
//! Why this is its own module rather than three lines at the construction site:
//! the cap has to hold for every carrier and every event, the spill file has to
//! land somewhere real, and the failure modes (no session directory, an
//! unwritable directory, a multi-byte character straddling the preview
//! boundary) all have to degrade to "still capped" rather than "capped only
//! when the disk cooperates". Without the cap a single runaway hook floods
//! every request for the rest of the session, silently and unboundedly: the
//! author sees a working hook and the model sees 12,000 characters of filler
//! ahead of the user's actual prompt.
//!
//! Counting is in BYTES, which is a conservative reading of "characters": a
//! string under 10,000 bytes is under 10,000 characters, and the preview is cut
//! back to a UTF-8 boundary so a truncated multi-byte sequence can never reach
//! the JSON encoder.

const std = @import("std");
const rt = @import("zcode_runtime");
const clock = @import("clock.zig");
const paths = @import("paths.zig");

/// "capped at 10,000 characters".
pub const max_chars: usize = 10_000;

/// "a preview of up to the first 2,000 characters".
pub const preview_chars: usize = 2_000;

/// Owns the replacement strings `apply` built during one hook run. The
/// replacements stand in for slices that borrow from the hook's parsed stdout,
/// so they have to live at least as long as that parse does; the caller
/// `defer`s `deinit` at the same scope.
pub const Store = struct {
    items: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *Store, allocator: std.mem.Allocator) void {
        for (self.items.items) |s| allocator.free(s);
        self.items.deinit(allocator);
    }

    fn keep(self: *Store, allocator: std.mem.Allocator, owned: []u8) ?[]const u8 {
        self.items.append(allocator, owned) catch {
            allocator.free(owned);
            return null;
        };
        return owned;
    }
};

/// Where the overflow file goes. `dir` is the session directory (empty when the
/// caller could not work one out, in which case the text is still capped --
/// just down to its preview, with the replacement saying so rather than naming
/// a path that does not exist). `event_name` and `label` only shape the
/// filename, so one event that overflows two different carriers writes two
/// distinguishable files.
pub const Site = struct {
    dir: []const u8,
    event_name: []const u8,
    label: []const u8,
};

/// Cap one carrier. Returns `text` unchanged when it already fits; otherwise
/// returns the documented replacement (file path + preview), kept alive by
/// `store`.
pub fn apply(
    allocator: std.mem.Allocator,
    store: *Store,
    site: Site,
    text: []const u8,
) []const u8 {
    if (text.len <= max_chars) return text;
    const preview = truncateUtf8(text, preview_chars);

    const saved: ?[]u8 = if (site.dir.len > 0) spill(allocator, site, text) else null;
    defer if (saved) |p| allocator.free(p);

    const replacement: []u8 = if (saved) |path| std.fmt.allocPrint(
        allocator,
        "[Hook output was {d} characters, over the {d}-character limit. " ++
            "The full output is saved at {s}. The first {d} characters follow.]\n{s}",
        .{ text.len, max_chars, path, preview.len, preview },
    ) catch return preview else std.fmt.allocPrint(
        allocator,
        "[Hook output was {d} characters, over the {d}-character limit, and could " ++
            "not be saved to the session directory. The first {d} characters follow.]\n{s}",
        .{ text.len, max_chars, preview.len, preview },
    ) catch return preview;

    return store.keep(allocator, replacement) orelse preview;
}

/// PreCompact stdout's variant: "Claude Code cuts longer output at the cap and
/// appends a marker." No spill file, because the string is a set of compaction
/// instructions rather than context -- handing the summariser a path instead of
/// the instructions would silently drop them.
pub fn applyTruncating(
    allocator: std.mem.Allocator,
    store: *Store,
    text: []const u8,
) []const u8 {
    if (text.len <= max_chars) return text;
    const head = truncateUtf8(text, max_chars);
    const replacement = std.fmt.allocPrint(
        allocator,
        "{s}\n[Hook output truncated at {d} characters.]",
        .{ head, max_chars },
    ) catch return head;
    return store.keep(allocator, replacement) orelse head;
}

/// Cut `text` to at most `max` bytes without splitting a UTF-8 sequence.
pub fn truncateUtf8(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var end = max;
    // A continuation byte is 0b10xxxxxx; back off until `end` is the start of a
    // code point (or 0, for input that is not valid UTF-8 at all).
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    return text[0..end];
}

/// The session directory the overflow file belongs in. The transcript path is
/// the authoritative answer -- it IS a file in that directory, and every hook
/// payload already carries it -- so its dirname is preferred. With no transcript
/// (a dispatch outside a live session), fall back to `{zcode_home}/sessions`,
/// which is where a session file would have gone. Returns null when neither is
/// available; the caller then caps without a file. Caller owns the result.
pub fn sessionDirAlloc(
    allocator: std.mem.Allocator,
    transcript_path: []const u8,
    zcode_home: []const u8,
) ?[]u8 {
    if (transcript_path.len > 0) {
        if (std.fs.path.dirname(transcript_path)) |d| {
            if (d.len > 0) return allocator.dupe(u8, d) catch null;
        }
    }
    if (zcode_home.len > 0) {
        return std.fs.path.join(allocator, &.{ zcode_home, "sessions" }) catch null;
    }
    return null;
}

/// Monotonic suffix so two carriers overflowing in the same nanosecond cannot
/// collide on a filename.
var spill_seq: std.atomic.Value(u64) = .init(0);

/// Write the full text to a file in the session directory and return its path,
/// or null if anything about that failed. Every failure here is non-fatal by
/// construction: the cap still applies, the replacement just says the output
/// could not be saved.
fn spill(allocator: std.mem.Allocator, site: Site, text: []const u8) ?[]u8 {
    paths.ensureDir(site.dir) catch return null;
    const stamp: u64 = @bitCast(@as(i64, @truncate(clock.nowNanos())));
    const seq = spill_seq.fetchAdd(1, .monotonic);
    const name = std.fmt.allocPrint(allocator, "hook-output-{s}-{s}-{x}-{d}.txt", .{
        site.event_name,
        site.label,
        stamp,
        seq,
    }) catch return null;
    defer allocator.free(name);
    const path = std.fs.path.join(allocator, &.{ site.dir, name }) catch return null;
    var ok = false;
    defer if (!ok) allocator.free(path);
    std.Io.Dir.cwd().writeFile(rt.io, .{ .sub_path = path, .data = text }) catch return null;
    ok = true;
    return path;
}

const testing = std.testing;

test "a string at or under the cap is returned untouched" {
    const allocator = testing.allocator;
    var store: Store = .{};
    defer store.deinit(allocator);
    const text = "short";
    const out = apply(allocator, &store, .{ .dir = "", .event_name = "SessionStart", .label = "additionalContext" }, text);
    try testing.expectEqual(text.ptr, out.ptr);
    try testing.expectEqual(@as(usize, 0), store.items.items.len);
}

test "an over-cap string with no session directory still loses its tail" {
    const allocator = testing.allocator;
    var store: Store = .{};
    defer store.deinit(allocator);

    const body = try allocator.alloc(u8, 12_000);
    defer allocator.free(body);
    @memset(body, 'x');
    @memcpy(body[0..4], "HEAD");
    @memcpy(body[body.len - 4 ..], "TAIL");

    const out = apply(allocator, &store, .{ .dir = "", .event_name = "SessionStart", .label = "additionalContext" }, body);
    try testing.expect(std.mem.indexOf(u8, out, "HEAD") != null);
    try testing.expect(std.mem.indexOf(u8, out, "TAIL") == null);
    try testing.expect(out.len < max_chars);
}

test "an over-cap string is spilled to the session directory and replaced by path plus preview" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try @import("test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(dir);

    var store: Store = .{};
    defer store.deinit(allocator);

    const body = try allocator.alloc(u8, 12_000);
    defer allocator.free(body);
    @memset(body, 'y');
    @memcpy(body[0..4], "HEAD");
    @memcpy(body[body.len - 4 ..], "TAIL");

    const out = apply(allocator, &store, .{ .dir = dir, .event_name = "SessionStart", .label = "additionalContext" }, body);
    try testing.expect(std.mem.indexOf(u8, out, "HEAD") != null);
    try testing.expect(std.mem.indexOf(u8, out, "TAIL") == null);
    // The preview is bounded by the documented 2,000 characters; the envelope
    // around it is a fixed sentence, so the whole replacement stays far under
    // the cap it is enforcing.
    try testing.expect(out.len < max_chars);
    try testing.expect(std.mem.indexOf(u8, out, "hook-output-SessionStart-additionalContext-") != null);

    // The named file exists and holds the WHOLE output, tail included.
    const marker = "saved at ";
    const start = std.mem.indexOf(u8, out, marker).? + marker.len;
    const end = std.mem.indexOfPos(u8, out, start, ".txt").? + ".txt".len;
    const path = out[start..end];
    const saved = try std.Io.Dir.cwd().readFileAlloc(rt.io, path, allocator, .limited(64 * 1024));
    defer allocator.free(saved);
    try testing.expectEqual(body.len, saved.len);
    try testing.expect(std.mem.endsWith(u8, saved, "TAIL"));
}

test "PreCompact-style truncation keeps the head and appends a marker" {
    const allocator = testing.allocator;
    var store: Store = .{};
    defer store.deinit(allocator);

    const body = try allocator.alloc(u8, 12_000);
    defer allocator.free(body);
    @memset(body, 'z');
    @memcpy(body[0..4], "HEAD");
    @memcpy(body[body.len - 4 ..], "TAIL");

    const out = applyTruncating(allocator, &store, body);
    try testing.expect(std.mem.indexOf(u8, out, "HEAD") != null);
    try testing.expect(std.mem.indexOf(u8, out, "TAIL") == null);
    try testing.expect(std.mem.endsWith(u8, out, "truncated at 10000 characters.]"));
    // The kept head is the whole cap, not the 2,000-character preview.
    try testing.expect(out.len > max_chars);
}

test "truncateUtf8 never splits a multi-byte code point" {
    // "é" is two bytes; cutting at 1 byte into it must drop it entirely.
    const text = "aé";
    try testing.expectEqualStrings("a", truncateUtf8(text, 2));
    try testing.expectEqualStrings("aé", truncateUtf8(text, 3));
    try testing.expectEqualStrings("a", truncateUtf8(text, 1));
}

test "sessionDirAlloc prefers the transcript's directory and falls back to zcode home" {
    const allocator = testing.allocator;

    const from_transcript = sessionDirAlloc(allocator, "/tmp/zc/projects/abc/sess.jsonl", "/tmp/home").?;
    defer allocator.free(from_transcript);
    try testing.expectEqualStrings("/tmp/zc/projects/abc", from_transcript);

    const from_home = sessionDirAlloc(allocator, "", "/tmp/home").?;
    defer allocator.free(from_home);
    try testing.expectEqualStrings("/tmp/home/sessions", from_home);

    try testing.expect(sessionDirAlloc(allocator, "", "") == null);
}
