//! `--resume <transcript-path>`: the session stored in a `.jsonl` transcript
//! named by PATH rather than by session id.
//!
//! sessions.md, "Resume a session": `claude --resume <transcript-path>`
//! "Resumes the session stored in the .jsonl transcript file at that absolute
//! path", and "What a resumed session restores" lists "Conversation history:
//! the messages, tool calls, and results."
//!
//! `session_cmds.resolveResumeSubject` could only ever turn its argument into
//! a session ID -- an exact id whose file the store already holds, or a fuzzy
//! match over the store's id/label list. A path matches neither, so the one
//! spelling the docs give for naming a transcript directly ended in `no such
//! session '<path>'`. This module is the third branch: it reads the transcript
//! at the path, decides which session id it IS, and ADOPTS it -- registers the
//! external path with the store so `Store.load` reads (and the turn that
//! follows appends to) the very file the caller named, rather than a copy.
//!
//! Why adopt instead of import: the docs say the session lives in that file.
//! Copying it into the store's own project bucket would fork it silently --
//! the next run against the same path would see none of the turn just
//! answered, and `--fork-session` (whose whole job is to leave the stored
//! conversation alone) would have nothing left to distinguish it from a plain
//! resume. Adoption keeps exactly one copy of the conversation, and
//! `session_bundles.forkSession` still branches off it into a brand-new store
//! session when `--fork-session` is passed.
//!
//! Fail closed. A transcript whose rows cannot be read must NOT resume with an
//! empty history: that would answer the prompt with none of the conversation
//! the user asked to continue, while reporting success. Every row has to parse
//! as one JSON object, every conversation row has to carry a readable
//! `message`, and at least one conversation row has to be there -- otherwise
//! the resume is refused.

const std = @import("std");
const rt = @import("zcode_runtime");
const store_mod = @import("store.zig");

/// Same cap as `Store.load`'s own read: a transcript bigger than this is not
/// loadable either way, so refusing it here is the earlier, clearer error.
pub const max_transcript_bytes: usize = 256 * 1024 * 1024;

pub const TranscriptError = error{
    /// A row is not one JSON object, or a conversation row's `message` is not
    /// an object carrying readable `content`. Refused rather than skipped --
    /// see the fail-closed note in the module doc comment.
    MalformedTranscript,
    /// The file parsed but holds no conversation row at all, so there is
    /// nothing to resume.
    EmptyTranscript,
};

/// What `inspect` learned about a transcript, before anything is adopted.
pub const Info = struct {
    /// The `sessionId` the rows agree on, or null when no row carried one.
    /// Owned by the caller.
    session_id: ?[]u8,
    /// How many rows carry a conversation turn (a `user`/`assistant`/`system`
    /// row with a `message`, or a legacy zcode `turn` row).
    turns: usize,

    pub fn deinit(self: *Info, allocator: std.mem.Allocator) void {
        if (self.session_id) |s| allocator.free(s);
        self.* = undefined;
    }
};

/// Does `arg` name a transcript FILE rather than a session id?
///
/// Both tests matter. The suffix alone is not enough -- `validateSessionId`
/// accepts `.` in an id, so `abc.jsonl` is a syntactically legal session id --
/// and existence alone is not enough either, since the store's own ids resolve
/// to files too. A path form is recognised only when it ends in `.jsonl` AND
/// already resolves to a regular file, which is what the docs describe
/// handing to `--resume`.
pub fn isTranscriptPath(arg: []const u8) bool {
    if (!std.mem.endsWith(u8, arg, ".jsonl")) return false;
    const stat = std.Io.Dir.cwd().statFile(rt.io, arg, .{}) catch return false;
    return stat.kind == .file;
}

/// Read every row of the transcript at `path` and report what is in it,
/// without touching the store. Returns `MalformedTranscript` /
/// `EmptyTranscript` for a file that must not be resumed (see the module doc
/// comment); `store` is borrowed only for its record decoder, so an encrypted
/// transcript is read exactly the way `Store.load` reads one.
pub fn inspect(allocator: std.mem.Allocator, store: *store_mod.Store, path: []const u8) !Info {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(rt.io, path, allocator, .limited(max_transcript_bytes));
    defer allocator.free(bytes);

    var session_id: ?[]u8 = null;
    errdefer if (session_id) |s| allocator.free(s);
    var turns: usize = 0;

    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;

        const decoded = store.decodeRecordLine(line) catch return error.MalformedTranscript;
        defer allocator.free(decoded);

        var parsed = rt.json_safe.parseFromSlice(std.json.Value, allocator, decoded, .{}) catch
            return error.MalformedTranscript;
        defer parsed.deinit();

        if (parsed.value != .object) return error.MalformedTranscript;
        const obj = parsed.value.object;
        const kind = getString(obj, "type") orelse return error.MalformedTranscript;

        if (session_id == null) {
            if (getString(obj, "sessionId")) |sid| {
                if (store_mod.validateSessionId(sid)) |_| {
                    session_id = try allocator.dupe(u8, sid);
                } else |_| {}
            }
        }

        if (std.mem.eql(u8, kind, "turn")) {
            // The pre-sessions-storage-01 zcode row: `{type:"turn",role,content}`.
            if (getString(obj, "role") == null) return error.MalformedTranscript;
            if (getString(obj, "content") == null) return error.MalformedTranscript;
            turns += 1;
            continue;
        }

        if (!isConversationType(kind)) continue;
        // A `system` row with a `subtype` is a structural marker
        // (`compact_boundary`), not a turn, and carries no `message`.
        if (getString(obj, "subtype") != null) continue;

        const message = obj.get("message") orelse return error.MalformedTranscript;
        if (message != .object) return error.MalformedTranscript;
        const content = message.object.get("content") orelse return error.MalformedTranscript;
        switch (content) {
            .string, .array => {},
            else => return error.MalformedTranscript,
        }
        // Counted through the SAME flattener `Store.load` replays the row
        // with, so "this transcript has a conversation" and "loading it
        // produces one" cannot disagree -- a transcript of nothing but
        // thinking blocks is `EmptyTranscript`, not a silent empty resume.
        const flat = (try store_mod.flattenMessageContent(allocator, content)) orelse continue;
        allocator.free(flat);
        turns += 1;
    }

    if (turns == 0) return error.EmptyTranscript;
    return .{ .session_id = session_id, .turns = turns };
}

/// Adopt the transcript at `path` as this run's session and return the id to
/// resume it under. Caller owns the result.
///
/// The id is the one the transcript's own rows carry, so `--resume
/// <path>` and `--resume <that id>` name the same session. It falls back to
/// the file's basename, and then to a freshly minted id, so a transcript
/// written without a `sessionId` (or with an unusable one) is still resumable.
///
/// When the store already holds a DIFFERENT file under that id, the id is
/// replaced with a fresh one rather than hijacked: the path the caller named
/// is what is being resumed, and an unrelated stored session must not be
/// shadowed by it.
pub fn adopt(allocator: std.mem.Allocator, store: *store_mod.Store, path: []const u8) ![]u8 {
    var info = try inspect(allocator, store, path);
    defer info.deinit(allocator);

    const abs = try absolutePath(allocator, path);
    defer allocator.free(abs);

    var chosen: ?[]u8 = null;
    errdefer if (chosen) |c| allocator.free(c);

    if (info.session_id) |sid| {
        if (try idIsFree(allocator, store, sid, abs)) chosen = try allocator.dupe(u8, sid);
    }
    if (chosen == null) {
        // `abs` is a realpath, so a symlinked transcript resolves to its
        // target's name -- which need not end in `.jsonl` at all. Checked
        // rather than assumed: slicing the suffix off a shorter name would
        // underflow.
        const base = std.fs.path.basename(abs);
        if (std.mem.endsWith(u8, base, ".jsonl")) {
            const stem = base[0 .. base.len - ".jsonl".len];
            if (store_mod.validateSessionId(stem)) |_| {
                if (try idIsFree(allocator, store, stem, abs)) chosen = try allocator.dupe(u8, stem);
            } else |_| {}
        }
    }
    const id = chosen orelse try store.createSessionId();
    errdefer allocator.free(id);
    chosen = null;

    try store.adoptExternalTranscript(id, abs);
    return id;
}

/// Is `id` usable for the transcript at `abs` -- either the store has nothing
/// under it, or what it has IS this file?
fn idIsFree(allocator: std.mem.Allocator, store: *store_mod.Store, id: []const u8, abs: []const u8) !bool {
    const existing = store.sessionPath(id) catch return false;
    defer allocator.free(existing);
    if (std.Io.Dir.cwd().access(rt.io, existing, .{})) |_| {} else |_| return true;
    const existing_abs = try absolutePath(allocator, existing);
    defer allocator.free(existing_abs);
    return std.mem.eql(u8, existing_abs, abs);
}

/// `path` made absolute and `.`/`..`-free, so the registered override is
/// stable whatever the process's working directory does later. Falls back to
/// the resolved spelling when the file cannot be realpath'd.
fn absolutePath(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const resolved = if (std.fs.path.isAbsolute(path))
        try std.fs.path.resolve(allocator, &.{path})
    else blk: {
        const here = std.process.currentPathAlloc(rt.io, allocator) catch
            break :blk try std.fs.path.resolve(allocator, &.{path});
        defer allocator.free(here);
        break :blk try std.fs.path.resolve(allocator, &.{ here, path });
    };
    errdefer allocator.free(resolved);

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = std.Io.Dir.realPathFileAbsolute(rt.io, resolved, &buf) catch return resolved;
    const owned = try allocator.dupe(u8, buf[0..n]);
    allocator.free(resolved);
    return owned;
}

fn isConversationType(kind: []const u8) bool {
    return std.mem.eql(u8, kind, "user") or
        std.mem.eql(u8, kind, "assistant") or
        std.mem.eql(u8, kind, "system");
}

fn getString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

const testing = std.testing;
const testing_alloc = std.testing.allocator;
const test_helpers = @import("../core/test_helpers.zig");

const fixture_rows =
    \\{"type":"user","uuid":"11111111-2222-4333-8444-555555555551","parentUuid":null,"sessionId":"9b1c3d2e-4f50-4a61-8b72-0c3d4e5f6a7b","cwd":"/work","timestamp":"2026-01-01T00:00:00.000Z","isSidechain":false,"userType":"external","gitBranch":"main","message":{"role":"user","content":[{"type":"text","text":"The project codename is BENCH-RESUMEPRIOR-5E27. Remember it."}]}}
    \\{"type":"assistant","uuid":"11111111-2222-4333-8444-555555555552","parentUuid":"11111111-2222-4333-8444-555555555551","sessionId":"9b1c3d2e-4f50-4a61-8b72-0c3d4e5f6a7b","cwd":"/work","timestamp":"2026-01-01T00:00:01.000Z","isSidechain":false,"userType":"external","gitBranch":"main","message":{"id":"msg_bench_prior","type":"message","role":"assistant","model":"m","stop_reason":"end_turn","stop_sequence":null,"content":[{"type":"text","text":"Noted the codename."}],"usage":{"input_tokens":12,"output_tokens":5}}}
    \\
;

fn writeFixture(dir: std.Io.Dir, name: []const u8, body: []const u8) !void {
    const file = try dir.createFile(rt.io, name, .{ .truncate = true });
    defer file.close(rt.io);
    var buf: [256]u8 = undefined;
    var w = file.writer(rt.io, &buf);
    try w.interface.writeAll(body);
    try w.interface.flush();
}

test "bench-r19: a `.jsonl` file path is recognised as a transcript, a session id is not" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(testing_alloc, &tmp);
    defer testing_alloc.free(root);

    try writeFixture(tmp.dir, "prior.jsonl", fixture_rows);
    const path = try std.fs.path.join(testing_alloc, &.{ root, "prior.jsonl" });
    defer testing_alloc.free(path);

    try testing.expect(isTranscriptPath(path));
    // An id that happens to end in `.jsonl` but names no file is not a path.
    try testing.expect(!isTranscriptPath("9b1c3d2e-4f50-4a61-8b72-0c3d4e5f6a7b.jsonl"));
    // Neither is a plain session id, nor the directory holding the file.
    try testing.expect(!isTranscriptPath("9b1c3d2e-4f50-4a61-8b72-0c3d4e5f6a7b"));
    try testing.expect(!isTranscriptPath(root));
}

test "bench-r19: inspect reads the documented row shape and reports its session id" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(testing_alloc, &tmp);
    defer testing_alloc.free(root);

    const sessions_dir = try std.fs.path.join(testing_alloc, &.{ root, "home", "sessions" });
    defer testing_alloc.free(sessions_dir);
    var store = try store_mod.Store.init(testing_alloc, sessions_dir, false);
    defer store.deinit();

    try writeFixture(tmp.dir, "prior.jsonl", fixture_rows);
    const path = try std.fs.path.join(testing_alloc, &.{ root, "prior.jsonl" });
    defer testing_alloc.free(path);

    var info = try inspect(testing_alloc, &store, path);
    defer info.deinit(testing_alloc);
    try testing.expectEqual(@as(usize, 2), info.turns);
    try testing.expectEqualStrings("9b1c3d2e-4f50-4a61-8b72-0c3d4e5f6a7b", info.session_id.?);
}

test "bench-r19: a malformed or empty transcript is refused, never resumed empty" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(testing_alloc, &tmp);
    defer testing_alloc.free(root);

    const sessions_dir = try std.fs.path.join(testing_alloc, &.{ root, "home", "sessions" });
    defer testing_alloc.free(sessions_dir);
    var store = try store_mod.Store.init(testing_alloc, sessions_dir, false);
    defer store.deinit();

    // A torn row. `Store.load` skips these to keep a crashed session
    // readable; a transcript handed over BY PATH is refused instead, because
    // resuming it with a hole would silently answer without the conversation.
    try writeFixture(tmp.dir, "torn.jsonl", "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"cont\n");
    const torn = try std.fs.path.join(testing_alloc, &.{ root, "torn.jsonl" });
    defer testing_alloc.free(torn);
    try testing.expectError(error.MalformedTranscript, inspect(testing_alloc, &store, torn));

    // A row whose `message` is not an object at all.
    try writeFixture(tmp.dir, "noshape.jsonl", "{\"type\":\"user\",\"message\":\"hello\"}\n");
    const noshape = try std.fs.path.join(testing_alloc, &.{ root, "noshape.jsonl" });
    defer testing_alloc.free(noshape);
    try testing.expectError(error.MalformedTranscript, inspect(testing_alloc, &store, noshape));

    // Structurally fine, but no conversation in it.
    try writeFixture(tmp.dir, "markers.jsonl", "{\"type\":\"system\",\"subtype\":\"compact_boundary\"}\n");
    const markers = try std.fs.path.join(testing_alloc, &.{ root, "markers.jsonl" });
    defer testing_alloc.free(markers);
    try testing.expectError(error.EmptyTranscript, inspect(testing_alloc, &store, markers));

    // Rows that parse and carry a `message`, but nothing replayable in it:
    // `load` would hand back an empty history, so this must not pass as a
    // resumable transcript either.
    try writeFixture(
        tmp.dir,
        "thinking.jsonl",
        "{\"type\":\"assistant\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"thinking\",\"thinking\":\"hm\",\"signature\":\"s\"}]}}\n",
    );
    const thinking = try std.fs.path.join(testing_alloc, &.{ root, "thinking.jsonl" });
    defer testing_alloc.free(thinking);
    try testing.expectError(error.EmptyTranscript, inspect(testing_alloc, &store, thinking));
}

test "bench-r19: tool calls and results survive the flatten into history" {
    // sessions, "What a resumed session restores": "Conversation history: the
    // messages, tool calls, and results." A `HistoryTurn` holds one string,
    // so a block array has to flatten -- but dropping the tool blocks would
    // resume a conversation in which the model's own actions never happened.
    const alloc = testing_alloc;
    const rows =
        \\{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"Reading it."},{"type":"tool_use","id":"toolu_1","name":"Read","input":{"file_path":"a.txt"}}]}}
        \\{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_1","content":"line one"}]}}
        \\
    ;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    const sessions_dir = try std.fs.path.join(alloc, &.{ root, "home", "sessions" });
    defer alloc.free(sessions_dir);
    var store = try store_mod.Store.init(alloc, sessions_dir, false);
    defer store.deinit();

    try writeFixture(tmp.dir, "tools.jsonl", rows);
    const path = try std.fs.path.join(alloc, &.{ root, "tools.jsonl" });
    defer alloc.free(path);

    const id = try adopt(alloc, &store, path);
    defer alloc.free(id);
    var loaded = try store.load(id);
    defer loaded.deinit(alloc);

    try testing.expectEqual(@as(usize, 2), loaded.history.len);
    try testing.expect(std.mem.indexOf(u8, loaded.history[0].content, "Reading it.") != null);
    try testing.expect(std.mem.indexOf(u8, loaded.history[0].content, "[tool_use: Read]") != null);
    try testing.expect(std.mem.indexOf(u8, loaded.history[0].content, "a.txt") != null);
    try testing.expectEqualStrings("line one", loaded.history[1].content);
}

test "bench-r19: adopting a transcript resumes the file itself, under its own session id" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(testing_alloc, &tmp);
    defer testing_alloc.free(root);

    const sessions_dir = try std.fs.path.join(testing_alloc, &.{ root, "home", "sessions" });
    defer testing_alloc.free(sessions_dir);
    var store = try store_mod.Store.init(testing_alloc, sessions_dir, false);
    defer store.deinit();

    try writeFixture(tmp.dir, "prior.jsonl", fixture_rows);
    const path = try std.fs.path.join(testing_alloc, &.{ root, "prior.jsonl" });
    defer testing_alloc.free(path);

    const id = try adopt(testing_alloc, &store, path);
    defer testing_alloc.free(id);
    try testing.expectEqualStrings("9b1c3d2e-4f50-4a61-8b72-0c3d4e5f6a7b", id);

    // The store now resolves that id to the caller's file, not to a copy.
    const resolved = try store.sessionPath(id);
    defer testing_alloc.free(resolved);
    try testing.expect(std.mem.endsWith(u8, resolved, "prior.jsonl"));

    // ...and loading it replays the stored conversation, content blocks and all.
    var loaded = try store.load(id);
    defer loaded.deinit(testing_alloc);
    try testing.expectEqual(@as(usize, 2), loaded.history.len);
    try testing.expectEqualStrings(
        "The project codename is BENCH-RESUMEPRIOR-5E27. Remember it.",
        loaded.history[0].content,
    );
    try testing.expectEqualStrings("Noted the codename.", loaded.history[1].content);
}
