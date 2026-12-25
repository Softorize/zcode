//! Regression tests for data at rest: key loss and rotation, record binding,
//! sealed sidecars and history, erasure and retention, and state-dir modes.
//!
//! Every test points HOME at a throwaway directory and forces the file
//! keychain backend through `env` overrides, so none of them can read or
//! write a real keychain or a real `~/.zcode`.

const std = @import("std");
const rt = @import("zcode_runtime");
const env = @import("../core/env.zig");
const paths = @import("../core/paths.zig");
const keychain = @import("../core/keychain.zig");
const test_helpers = @import("../core/test_helpers.zig");
const repl_history = @import("../cli/repl_history.zig");
const tool_artifacts = @import("../core/tool_artifacts.zig");
const store_mod = @import("store.zig");
const at_rest = @import("at_rest.zig");
const erase = @import("erase.zig");
const bundles = @import("bundles.zig");
const comptime_str = @import("../core/comptime_str.zig");

const testing = std.testing;
const Store = store_mod.Store;

/// A throwaway HOME with the file keychain forced. `home` is the HOME dir,
/// `zhome` its `.zcode`, `sessions` the store's flat sessions dir.
const Sandbox = struct {
    tmp: testing.TmpDir,
    home: []u8,
    zhome: []u8,
    sessions: []u8,
    work: []u8,

    fn init() !Sandbox {
        const a = testing.allocator;
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const root = try test_helpers.tmpDirCwd(a, &tmp);
        defer a.free(root);
        const home = try std.fs.path.join(a, &.{ root, "home" });
        const zhome = try std.fs.path.join(a, &.{ home, ".zcode" });
        const sessions = try std.fs.path.join(a, &.{ zhome, "sessions" });
        const work = try std.fs.path.join(a, &.{ root, "work" });
        try std.Io.Dir.cwd().createDirPath(rt.io, zhome);
        try std.Io.Dir.cwd().createDirPath(rt.io, work);
        // Its own (empty) repository: otherwise a checkpoint of `work` is a
        // checkpoint of the zcode checkout this test runs in.
        const init_git = try std.process.run(a, rt.io, .{ .argv = &.{ "git", "-C", work, "init", "-q" }, .stdout_limit = .limited(64 * 1024), .stderr_limit = .limited(64 * 1024) });
        a.free(init_git.stdout);
        a.free(init_git.stderr);
        try env.setOverride("HOME", home);
        try env.setOverride("XDG_CONFIG_HOME", "");
        try env.setOverride("ZCODE_KEYCHAIN_BACKEND", "file");
        try env.setOverride("ZCODE_SESSION_KEY", "");
        try env.setOverride("ZCODE_SESSIONS_DIR", "");
        keychain.require_os_backend = false;
        return .{ .tmp = tmp, .home = home, .zhome = zhome, .sessions = sessions, .work = work };
    }

    fn deinit(self: *Sandbox) void {
        const a = testing.allocator;
        env.clearOverrides();
        keychain.require_os_backend = false;
        tool_artifacts.clearActiveSessionForTest();
        a.free(self.home);
        a.free(self.zhome);
        a.free(self.sessions);
        a.free(self.work);
        self.tmp.cleanup();
    }

    fn open(self: *Sandbox, encryption: bool) !Store {
        var s = try Store.init(testing.allocator, self.sessions, encryption);
        s.active_cwd = self.work;
        return s;
    }

    fn path(self: *Sandbox, rel: []const u8) ![]u8 {
        return std.fs.path.join(testing.allocator, &.{ self.zhome, rel });
    }
};

fn exists(p: []const u8) bool {
    std.Io.Dir.cwd().access(rt.io, p, .{}) catch return false;
    return true;
}

/// Does any file under `root` contain `needle`? Walks without following
/// symlinks.
fn treeContains(root: []const u8, needle: []const u8) !bool {
    const a = testing.allocator;
    var dir = std.Io.Dir.cwd().openDir(rt.io, root, .{ .iterate = true }) catch return false;
    defer dir.close(rt.io);
    var walker = try dir.walk(a);
    defer walker.deinit();
    while (try walker.next(rt.io)) |entry| {
        if (entry.kind != .file) continue;
        const bytes = entry.dir.readFileAlloc(rt.io, entry.basename, a, .limited(64 * 1024 * 1024)) catch continue;
        defer a.free(bytes);
        if (std.mem.indexOf(u8, bytes, needle) != null) return true;
    }
    return false;
}

fn sessionFile(store: *Store, id: []const u8) ![]u8 {
    return store.sessionPath(id);
}

// --- DATA-08: a lost key is never silently replaced -------------------------

test "data-at-rest: a deleted session key makes startup refuse, and no new key is minted" {
    var sb = try Sandbox.init();
    defer sb.deinit();
    {
        var s = try sb.open(true);
        defer s.deinit();
        try s.appendTurn("sess-keyloss", .user, "KEYLOSS-SENTINEL", "");
    }
    // Lose the key: every keychain entry that holds it (the current account
    // and the per-key copy).
    const key_blob = try sb.path("keychain/__session_key__.bin");
    defer testing.allocator.free(key_blob);
    {
        const kdir = try sb.path("keychain");
        defer testing.allocator.free(kdir);
        var d = try std.Io.Dir.cwd().openDir(rt.io, kdir, .{ .iterate = true });
        defer d.close(rt.io);
        var names: std.ArrayListUnmanaged([]u8) = .empty;
        defer {
            for (names.items) |n| testing.allocator.free(n);
            names.deinit(testing.allocator);
        }
        var it = d.iterate();
        while (try it.next(rt.io)) |e| if (std.mem.startsWith(u8, e.name, "__session_key")) try names.append(testing.allocator, try testing.allocator.dupe(u8, e.name));
        try testing.expect(names.items.len >= 1);
        for (names.items) |n| try d.deleteFile(rt.io, n);
    }

    try testing.expectError(error.SessionKeyMissing, Store.init(testing.allocator, sb.sessions, true));
    try testing.expect(!exists(key_blob));

    // An install last run by 0.12.117 has no key index: the encrypted
    // transcript alone is enough to refuse.
    const index = try sb.path(at_rest.index_file_name);
    defer testing.allocator.free(index);
    try std.Io.Dir.cwd().deleteFile(rt.io, index);
    try testing.expectError(error.SessionKeyMissing, Store.init(testing.allocator, sb.sessions, true));
    try testing.expect(!exists(key_blob));

    // Commands that erase or replace still open, without a key.
    var s = try Store.init(testing.allocator, sb.sessions, false);
    defer s.deinit();
    try testing.expect(!s.hasKey());
}

test "data-at-rest: a transcript under a missing key fails to load unless --allow-partial" {
    var sb = try Sandbox.init();
    defer sb.deinit();
    var s = try sb.open(false);
    defer s.deinit();
    try s.useTestKey(@splat(0x11));
    try s.appendTurn("sess-nokey", .user, "one", "");
    try s.appendTurn("sess-nokey", .assistant, "two", "");
    try s.useTestKey(@splat(0x22));
    try s.appendTurn("sess-nokey", .user, "three", "");
    s.integrity_quiet = true;

    try testing.expectError(error.SessionIntegrity, s.load("sess-nokey"));
    s.allow_partial = true;
    var loaded = try s.load("sess-nokey");
    defer loaded.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), loaded.history.len);
    try testing.expectEqual(@as(usize, 2), loaded.integrity.undecryptable);
    try testing.expect(loaded.integrity.unknown_kid_set);
}

test "data-at-rest: rotation keeps every session readable, and old and new keys mix in one transcript" {
    var sb = try Sandbox.init();
    defer sb.deinit();
    {
        var s = try sb.open(true);
        defer s.deinit();
        try s.appendTurn("sess-rot", .user, "before rotation", "");
        const r = try Store.rotateSessionKey(testing.allocator, s.zcode_home, s.keyring, false);
        try testing.expect(r.old_id != null);
        try testing.expect(!std.mem.eql(u8, &r.old_id.?, &r.new_id));
    }
    var s = try sb.open(true);
    defer s.deinit();
    try s.appendTurn("sess-rot", .assistant, "after rotation", "");
    var loaded = try s.load("sess-rot");
    defer loaded.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), loaded.history.len);
    try testing.expectEqualStrings("before rotation", loaded.history[0].content);
    try testing.expectEqual(@as(usize, 0), loaded.integrity.failures());
}

test "data-at-rest: a rotation stopped after any step still opens everything" {
    // The steps of `rotateSessionKey`, and where a kill can land between
    // them: (1) old key filed under its id, (2) new key filed under its id,
    // (3) index names the new key, (4) `__session_key__` overwritten -- and,
    // on macOS, `security` deletes before it adds, so (4) can also leave
    // `__session_key__` missing.
    const Stop = enum { after_per_key, after_index, current_missing };
    for ([_]Stop{ .after_per_key, .after_index, .current_missing }) |stop| {
        var sb = try Sandbox.init();
        defer sb.deinit();
        const a = testing.allocator;
        var old_key: at_rest.Key = undefined;
        {
            var s = try sb.open(true);
            defer s.deinit();
            try s.appendTurn("sess-kill", .user, "sealed under the old key", "");
            old_key = s.keyring.?.current;
        }
        var new_key: at_rest.Key = @splat(0x5a);
        new_key[3] = 1;
        try at_rest.writePerKeyAccount(a, old_key);
        try at_rest.writePerKeyAccount(a, new_key);
        if (stop != .after_per_key) {
            try at_rest.writeIndex(a, sb.zhome, at_rest.keyId(new_key), &.{ at_rest.keyId(old_key), at_rest.keyId(new_key) });
        }
        if (stop == .current_missing) {
            _ = try keychain.delete(a, at_rest.current_key_account);
        }

        var s = try sb.open(true);
        defer s.deinit();
        var loaded = try s.load("sess-kill");
        defer loaded.deinit(a);
        try testing.expectEqual(@as(usize, 1), loaded.history.len);
        if (stop != .after_per_key) {
            // The rotation counts as done: new items use the new key.
            try testing.expectEqualSlices(u8, &at_rest.keyId(new_key), &s.keyring.?.current_id);
        }
        try s.appendTurn("sess-kill", .assistant, "written after the interrupted rotation", "");
        var again = try s.load("sess-kill");
        defer again.deinit(a);
        try testing.expectEqual(@as(usize, 2), again.history.len);
    }
}

// --- DATA-13: records are bound to their session and position ---------------

fn readLines(p: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(rt.io, p, testing.allocator, .limited(64 * 1024 * 1024));
}

fn writePrivate(p: []const u8, bytes: []const u8) !void {
    const f = try std.Io.Dir.cwd().createFile(rt.io, p, .{ .truncate = true, .permissions = std.Io.File.Permissions.fromMode(0o600) });
    defer f.close(rt.io);
    try f.writeStreamingAll(rt.io, bytes);
}

fn writeAll(p: []const u8, bytes: []const u8) !void {
    const f = try std.Io.Dir.cwd().createFile(rt.io, p, .{ .truncate = true });
    defer f.close(rt.io);
    try f.writeStreamingAll(rt.io, bytes);
}

test "data-at-rest: a record spliced in from another session is rejected" {
    var sb = try Sandbox.init();
    defer sb.deinit();
    const a = testing.allocator;
    var s = try sb.open(false);
    defer s.deinit();
    try s.useTestKey(@splat(0x33));
    s.integrity_quiet = true;
    try s.appendTurn("sess-A", .user, "SPLICE-FROM-A", "");
    try s.appendTurn("sess-B", .user, "b one", "");
    try s.appendTurn("sess-B", .assistant, "b two", "");

    const pa = try sessionFile(&s, "sess-A");
    defer a.free(pa);
    const pb = try sessionFile(&s, "sess-B");
    defer a.free(pb);
    const la = try readLines(pa);
    defer a.free(la);
    const lb = try readLines(pb);
    defer a.free(lb);
    const spliced = try std.mem.concat(a, u8, &.{ la, lb });
    defer a.free(spliced);
    try writeAll(pb, spliced);

    try testing.expectError(error.SessionIntegrity, s.load("sess-B"));
    s.allow_partial = true;
    var loaded = try s.load("sess-B");
    defer loaded.deinit(a);
    try testing.expectEqual(@as(usize, 1), loaded.integrity.foreign);
    try testing.expectEqual(@as(usize, 2), loaded.history.len);
    for (loaded.history) |t| try testing.expect(std.mem.indexOf(u8, t.content, "SPLICE-FROM-A") == null);
}

test "data-at-rest: reordered or removed records are detected" {
    var sb = try Sandbox.init();
    defer sb.deinit();
    const a = testing.allocator;
    var s = try sb.open(false);
    defer s.deinit();
    try s.useTestKey(@splat(0x44));
    s.integrity_quiet = true;
    try s.appendTurn("sess-order", .user, "one", "");
    try s.appendTurn("sess-order", .assistant, "two", "");
    try s.appendTurn("sess-order", .user, "three", "");
    const p = try sessionFile(&s, "sess-order");
    defer a.free(p);
    const original = try readLines(p);
    defer a.free(original);
    var lines: std.ArrayListUnmanaged([]const u8) = .empty;
    defer lines.deinit(a);
    var it = std.mem.splitScalar(u8, original, '\n');
    while (it.next()) |l| if (l.len > 0) try lines.append(a, l);
    try testing.expectEqual(@as(usize, 3), lines.items.len);

    // Swap the last two.
    const swapped = try std.mem.concat(a, u8, &.{ lines.items[0], "\n", lines.items[2], "\n", lines.items[1], "\n" });
    defer a.free(swapped);
    try writeAll(p, swapped);
    try testing.expectError(error.SessionIntegrity, s.load("sess-order"));

    // Drop the middle one.
    const dropped = try std.mem.concat(a, u8, &.{ lines.items[0], "\n", lines.items[2], "\n" });
    defer a.free(dropped);
    try writeAll(p, dropped);
    s.allow_partial = true;
    var loaded = try s.load("sess-order");
    defer loaded.deinit(a);
    try testing.expectEqual(@as(usize, 1), loaded.integrity.missing);
}

test "data-at-rest: 0.12.117 records (no binding) still load, flagged unbound, and new appends continue them" {
    var sb = try Sandbox.init();
    defer sb.deinit();
    const a = testing.allocator;
    var s = try sb.open(false);
    defer s.deinit();
    const key: at_rest.Key = @splat(0x55);
    try s.useTestKey(key);
    s.integrity_quiet = true;

    const p = try sessionFile(&s, "sess-legacy");
    defer a.free(p);
    if (std.fs.path.dirname(p)) |d| try paths.ensureDir(d);
    const rec = try at_rest.sealLegacyRecordForTest(a, key, "{\"type\":\"user\",\"uuid\":\"u1\",\"message\":{\"role\":\"user\",\"content\":\"legacy turn\"}}");
    defer a.free(rec);
    const line = try std.mem.concat(a, u8, &.{ rec, "\n" });
    defer a.free(line);
    try writeAll(p, line);

    try s.appendTurn("sess-legacy", .assistant, "new turn", "");
    var loaded = try s.load("sess-legacy");
    defer loaded.deinit(a);
    try testing.expectEqual(@as(usize, 2), loaded.history.len);
    try testing.expectEqual(@as(usize, 1), loaded.integrity.unbound);
    try testing.expectEqual(@as(usize, 0), loaded.integrity.failures());
}

test "data-at-rest: fork, rewind and checkpoint restore re-bind the records they copy" {
    var sb = try Sandbox.init();
    defer sb.deinit();
    const a = testing.allocator;
    var s = try sb.open(false);
    defer s.deinit();
    try s.useTestKey(@splat(0x66));
    s.integrity_quiet = true;
    try s.appendTurn("sess-src", .user, "keep", "aaaa0000-0000-0000-0000-000000000001");
    try s.appendTurn("sess-src", .assistant, "drop", "aaaa0000-0000-0000-0000-000000000002");
    try s.appendTurn("sess-src", .user, "keep too", "aaaa0000-0000-0000-0000-000000000003");

    var forked = try bundles.forkSession(a, &s, "sess-src", null);
    defer forked.deinit(a);
    var f = try s.load(forked.session_id);
    defer f.deinit(a);
    try testing.expectEqual(@as(usize, 3), f.history.len);
    try testing.expectEqual(@as(usize, 0), f.integrity.failures());

    // Removing a record from the middle renumbers the survivors.
    try testing.expectEqual(@as(usize, 1), try s.removeTurnByUuid("sess-src", "aaaa0000-0000-0000-0000-000000000002"));
    var r = try s.load("sess-src");
    defer r.deinit(a);
    try testing.expectEqual(@as(usize, 2), r.history.len);
    try testing.expectEqual(@as(usize, 0), r.integrity.failures());

    // A checkpoint is sealed, and restoring it makes a session that loads.
    var cp = try bundles.saveCheckpoint(a, &s, sb.work, "sess-src", "cp");
    defer cp.deinit(a);
    const raw = try readLines(cp.path);
    defer a.free(raw);
    try testing.expect(at_rest.isSealedBlob(raw));
    try testing.expect(std.mem.indexOf(u8, raw, "keep too") == null);
    var undo = try bundles.undoToCheckpoint(a, &s, sb.work, "sess-src", cp.id);
    defer undo.deinit(a);
    var u = try s.load(undo.session_id);
    defer u.deinit(a);
    try testing.expectEqual(@as(usize, 2), u.history.len);
}

// --- DATA-01: sidecars and prompt history are sealed ------------------------

test "data-at-rest: first-prompt and title sidecars are sealed; legacy plaintext ones are re-sealed on read" {
    var sb = try Sandbox.init();
    defer sb.deinit();
    const a = testing.allocator;
    var s = try sb.open(false);
    defer s.deinit();
    try s.useTestKey(@splat(0x77));
    try s.appendTurn("sess-side", .user, "x", "");
    _ = try s.setFirstPromptIfAbsent("sess-side", "FIRSTPROMPT-SENTINEL");
    try s.setAiTitle("sess-side", "TITLE-SENTINEL");
    try testing.expect(!try treeContains(sb.zhome, "FIRSTPROMPT-SENTINEL"));
    try testing.expect(!try treeContains(sb.zhome, "TITLE-SENTINEL"));
    const fp = (try s.readFirstPrompt("sess-side")).?;
    defer a.free(fp);
    try testing.expectEqualStrings("FIRSTPROMPT-SENTINEL", fp);

    // A plaintext sidecar from 0.12.117: read as it is, then sealed in place.
    const p = try sessionFile(&s, "sess-side");
    defer a.free(p);
    const label_path = try std.mem.concat(a, u8, &.{ p[0 .. p.len - ".jsonl".len], ".label" });
    defer a.free(label_path);
    try writeAll(label_path, "LEGACY-LABEL\n");
    const label = (try s.readLabel("sess-side")).?;
    defer a.free(label);
    try testing.expectEqualStrings("LEGACY-LABEL", label);
    try testing.expect(!try treeContains(sb.zhome, "LEGACY-LABEL"));
    const again = (try s.readLabel("sess-side")).?;
    defer a.free(again);
    try testing.expectEqualStrings("LEGACY-LABEL", again);
}

test "data-at-rest: prompt history is sealed, and 10,000 sealed entries load newest-first" {
    var sb = try Sandbox.init();
    defer sb.deinit();
    const a = testing.allocator;
    var kr = at_rest.Keyring.initForTest(a, @splat(0x78));
    defer kr.deinit();
    at_rest.install(&kr);
    defer at_rest.install(null);

    // 9,950 sealed lines written at once (as a long-lived install has them),
    // then 50 through the real append path.
    var log: std.ArrayListUnmanaged(u8) = .empty;
    defer log.deinit(a);
    var i: usize = 0;
    while (i < 9_950) : (i += 1) {
        const entry = try std.fmt.allocPrint(a, "{{\"display\":\"prompt number {d}\",\"pastedContents\":{{}},\"timestamp\":{d},\"project\":\"/repo\",\"sessionId\":\"\"}}", .{ i, i });
        defer a.free(entry);
        const sealed = try at_rest.sealText(a, &kr, entry, .history, &.{});
        defer a.free(sealed);
        try log.appendSlice(a, sealed);
        try log.append(a, '\n');
    }
    const log_path = try sb.path("history.jsonl");
    defer a.free(log_path);
    try writePrivate(log_path, log.items);
    while (i < 10_000) : (i += 1) {
        var buf: [64]u8 = undefined;
        repl_history.appendPrompt(a, "/repo", try std.fmt.bufPrint(&buf, "prompt number {d}", .{i}));
    }
    // The REPL's own recall-ring size.
    const items = try repl_history.loadWorkspacePrompts(a, "/repo", 500);
    defer repl_history.freeSearchItems(a, items);
    try testing.expectEqual(@as(usize, 500), items.len);
    try testing.expectEqualStrings("prompt number 9999", items[0].prompt);
    try testing.expectEqualStrings("prompt number 9500", items[499].prompt);
    try testing.expect(!try treeContains(sb.zhome, "prompt number 42"));
}

test "data-at-rest: legacy plaintext history lines are read, then re-sealed in place" {
    var sb = try Sandbox.init();
    defer sb.deinit();
    const a = testing.allocator;
    var kr = at_rest.Keyring.initForTest(a, @splat(0x79));
    defer kr.deinit();

    // A log as 0.12.117 wrote it, then one sealed line after the upgrade.
    const log_path = try sb.path("history.jsonl");
    defer a.free(log_path);
    try writeAll(log_path, "{\"display\":\"LEGACY-HISTORY-SENTINEL\",\"pastedContents\":{},\"timestamp\":100,\"project\":\"/repo\",\"sessionId\":\"\"}\n");
    at_rest.install(&kr);
    defer at_rest.install(null);
    repl_history.appendPrompt(a, "/repo", "after the upgrade");

    const items = try repl_history.loadWorkspacePrompts(a, "/repo", 1);
    defer repl_history.freeSearchItems(a, items);
    try testing.expectEqualStrings("after the upgrade", items[0].prompt);
    // Even a read that never reached the legacy line re-sealed it.
    try testing.expect(!try treeContains(sb.zhome, "LEGACY-HISTORY-SENTINEL"));
    const all = try repl_history.loadWorkspacePrompts(a, "/repo", 10);
    defer repl_history.freeSearchItems(a, all);
    try testing.expectEqual(@as(usize, 2), all.len);
    try testing.expectEqualStrings("LEGACY-HISTORY-SENTINEL", all[1].prompt);
}

// --- DATA-11: erasure and retention cover the whole inventory ---------------

/// A session with one of everything the inventory lists, each holding
/// `sentinel`.
fn populate(sb: *Sandbox, s: *Store, id: []const u8, sentinel: []const u8) !void {
    const a = testing.allocator;
    try s.appendTurn(id, .user, sentinel, "");
    try s.appendTurn(id, .assistant, "reply", "");
    _ = try s.setFirstPromptIfAbsent(id, sentinel);
    try s.setAiTitle(id, sentinel);
    var cp = try bundles.saveCheckpoint(a, s, sb.work, id, "cp");
    cp.deinit(a);
    var share = try bundles.shareSession(a, s, id, "share");
    share.deinit(a);
    var art = try tool_artifacts.writeSessionArtifactInDir(a, s.sessions_dir, id, "Bash", sentinel);
    art.deinit(a);
    const spill_dir = try tool_artifacts.spillDir(a, s.zcode_home, s.sessions_dir);
    defer a.free(spill_dir);
    const spill = try std.fs.path.join(a, &.{ spill_dir, "shell-1-ab.txt" });
    defer a.free(spill);
    try writePrivate(spill, sentinel);
    const notes_dir = try std.fs.path.join(a, &.{ s.sessions_dir, "session-memory" });
    defer a.free(notes_dir);
    try paths.ensureDir(notes_dir);
    const notes_name = try std.fmt.allocPrint(a, "{s}.md", .{id});
    defer a.free(notes_name);
    const notes = try std.fs.path.join(a, &.{ notes_dir, notes_name });
    defer a.free(notes);
    try writePrivate(notes, sentinel);
    const cost_dir = try sb.path("session_cost");
    defer a.free(cost_dir);
    try paths.ensureDir(cost_dir);
    const cost = try std.fs.path.join(a, &.{ cost_dir, notes_name });
    defer a.free(cost);
    try writePrivate(cost, "{}");
    repl_history.appendPrompt(a, sb.work, sentinel);
}

test "data-at-rest: session delete erases every trace, plaintext or sealed, and leaves other sessions" {
    for ([_]bool{ false, true }) |sealed| {
        var sb = try Sandbox.init();
        defer sb.deinit();
        const a = testing.allocator;
        var s = try sb.open(false);
        defer s.deinit();
        var kr: ?at_rest.Keyring = null;
        if (sealed) {
            try s.useTestKey(@splat(0x88));
            kr = at_rest.Keyring.initForTest(a, @splat(0x88));
            at_rest.install(&kr.?);
        } else s.dropKeyForTest();
        defer if (kr) |*k| {
            at_rest.install(null);
            k.deinit();
        };

        try populate(&sb, &s, "sess-gone", "ERASE-ME-SENTINEL");
        try populate(&sb, &s, "sess-kept", "KEEP-ME-SENTINEL");
        if (!sealed) try testing.expect(try treeContains(sb.zhome, "ERASE-ME-SENTINEL"));

        var report: erase.Report = .{};
        try erase.eraseSession(a, &s, "sess-gone", &report);
        try testing.expectEqual(@as(usize, 1), report.sessions);
        try testing.expect(report.history_entries >= 1);
        try testing.expect(!try treeContains(sb.zhome, "ERASE-ME-SENTINEL"));
        try testing.expect(!erase.sessionExists(a, &s, "sess-gone"));
        try testing.expect(erase.sessionExists(a, &s, "sess-kept"));
        var kept = try s.load("sess-kept");
        defer kept.deinit(a);
        try testing.expectEqual(@as(usize, 2), kept.history.len);
        if (!sealed) try testing.expect(try treeContains(sb.zhome, "KEEP-ME-SENTINEL"));
        try testing.expectError(error.SessionNotFound, erase.eraseSession(a, &s, "sess-gone", &report));
    }
}

test "data-at-rest: retention removes the per-session inventory and old global entries" {
    var sb = try Sandbox.init();
    defer sb.deinit();
    const a = testing.allocator;
    var s = try sb.open(false);
    defer s.deinit();
    s.dropKeyForTest();
    try populate(&sb, &s, "sess-old", "RETENTION-SENTINEL");

    // Age everything sixty days.
    const sixty: i128 = 60 * 24 * 60 * 60 * std.time.ns_per_s;
    var dir = try std.Io.Dir.cwd().openDir(rt.io, sb.zhome, .{ .iterate = true });
    defer dir.close(rt.io);
    var walker = try dir.walk(a);
    defer walker.deinit();
    while (try walker.next(rt.io)) |entry| {
        const f = entry.dir.openFile(rt.io, entry.basename, .{ .mode = .read_only }) catch continue;
        defer f.close(rt.io);
        const old: std.Io.Timestamp = .{ .nanoseconds = @intCast(@import("../core/clock.zig").nowNanos() - sixty) };
        f.setTimestamps(rt.io, .{ .access_timestamp = .{ .new = old }, .modify_timestamp = .{ .new = old } }) catch {};
    }
    // The history line's own timestamp is what retention reads.
    const log_path = try sb.path("history.jsonl");
    defer a.free(log_path);
    try writeAll(log_path, "{\"display\":\"RETENTION-SENTINEL\",\"pastedContents\":{},\"timestamp\":100,\"project\":\"/repo\",\"sessionId\":\"\"}\n");

    const result = try s.cleanupOldSessions(30);
    try testing.expectEqual(@as(usize, 1), result.deleted);
    try testing.expect(!try treeContains(sb.zhome, "RETENTION-SENTINEL"));
}

test "data-at-rest: project purge erases the project's sessions and history lines" {
    var sb = try Sandbox.init();
    defer sb.deinit();
    const a = testing.allocator;
    var s = try sb.open(false);
    defer s.deinit();
    s.dropKeyForTest();
    try populate(&sb, &s, "sess-proj", "PURGE-SENTINEL");
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try @import("../cli/project_purge.zig").run(a, &s, sb.work, null, false, true, &out.writer);
    try testing.expect(std.mem.indexOf(u8, out.written(), "removed 1 session(s)") != null);
    try testing.expect(!try treeContains(sb.zhome, "PURGE-SENTINEL"));
}

// --- DATA-12: owner-only state ----------------------------------------------

fn modeOf(p: []const u8) !std.posix.mode_t {
    const st = try std.Io.Dir.cwd().statFile(rt.io, p, .{ .follow_symlinks = false });
    return st.permissions.toMode() & 0o777;
}

test "data-at-rest: a session leaves the zcode home and everything zcode creates in it owner-only" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var sb = try Sandbox.init();
    defer sb.deinit();
    const a = testing.allocator;
    // Start from a fresh home with the umask's default 0755.
    try std.Io.Dir.cwd().deleteTree(rt.io, sb.zhome);
    var s = try sb.open(true);
    defer s.deinit();
    try populate(&sb, &s, "sess-modes", "MODES");
    // Shell spill goes through the Bash tool's own writer.
    tool_artifacts.noteActiveSession("sess-modes");

    try testing.expectEqual(@as(std.posix.mode_t, 0o700), try modeOf(sb.zhome));
    var dir = try std.Io.Dir.cwd().openDir(rt.io, sb.zhome, .{ .iterate = true });
    defer dir.close(rt.io);
    var walker = try dir.walk(a);
    defer walker.deinit();
    while (try walker.next(rt.io)) |entry| {
        const full = try std.fs.path.join(a, &.{ sb.zhome, entry.path });
        defer a.free(full);
        const m = try modeOf(full);
        if (m & 0o077 != 0) {
            std.debug.print("group/world bits on {s}: {o}\n", .{ entry.path, m });
            return error.TestUnexpectedResult;
        }
    }
}

test "data-at-rest: an older install's 0755 tree is tightened once, without following symlinks" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var sb = try Sandbox.init();
    defer sb.deinit();
    const a = testing.allocator;
    const sub = try sb.path("projects/-p");
    defer a.free(sub);
    try std.Io.Dir.cwd().createDirPath(rt.io, sub);
    const spill = try sb.path("tool-results");
    defer a.free(spill);
    try std.Io.Dir.cwd().createDirPath(rt.io, spill);
    const spill_file = try std.fs.path.join(a, &.{ spill, "shell-1-a.txt" });
    defer a.free(spill_file);
    try writeAll(spill_file, "x");
    // An outside file reached through a symlink planted in the tree.
    const outside = try std.fs.path.join(a, &.{ sb.work, "outside.txt" });
    defer a.free(outside);
    try writeAll(outside, "not zcode's");
    for ([_][]const u8{ sb.zhome, sub, spill }) |d| {
        try std.Io.Dir.cwd().setFilePermissions(rt.io, d, std.Io.File.Permissions.fromMode(0o755), .{});
    }
    try std.Io.Dir.cwd().setFilePermissions(rt.io, spill_file, std.Io.File.Permissions.fromMode(0o644), .{});
    try std.Io.Dir.cwd().setFilePermissions(rt.io, outside, std.Io.File.Permissions.fromMode(0o644), .{});
    const link = try std.fs.path.join(a, &.{ spill, "link.txt" });
    defer a.free(link);
    try std.Io.Dir.cwd().symLink(rt.io, outside, link, .{});
    // A file others could write keeps its mode, as evidence for the doctor
    // and for the readers that refuse it.
    const writable = try std.fs.path.join(a, &.{ spill, "writable.json" });
    defer a.free(writable);
    try writeAll(writable, "{}");
    try std.Io.Dir.cwd().setFilePermissions(rt.io, writable, std.Io.File.Permissions.fromMode(0o666), .{});

    paths.tightenStateDirs(sb.zhome);
    try testing.expectEqual(@as(std.posix.mode_t, 0o666), try modeOf(writable));
    try testing.expectEqual(@as(std.posix.mode_t, 0o700), try modeOf(sb.zhome));
    try testing.expectEqual(@as(std.posix.mode_t, 0o700), try modeOf(sub));
    try testing.expectEqual(@as(std.posix.mode_t, 0o700), try modeOf(spill));
    try testing.expectEqual(@as(std.posix.mode_t, 0o600), try modeOf(spill_file));
    try testing.expectEqual(@as(std.posix.mode_t, 0o644), try modeOf(outside));
}

test "data-at-rest: ensureDir creates state directories 0700 and leaves others alone" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var sb = try Sandbox.init();
    defer sb.deinit();
    const a = testing.allocator;
    const state = try std.fs.path.join(a, &.{ sb.work, ".zcode", "plans" });
    defer a.free(state);
    try paths.ensureDir(state);
    try testing.expectEqual(@as(std.posix.mode_t, 0o700), try modeOf(state));
    const plain = try std.fs.path.join(a, &.{ sb.work, "src", "lib" });
    defer a.free(plain);
    try paths.ensureDir(plain);
    try testing.expect(paths.isPrivateStatePath(state));
    try testing.expect(!paths.isPrivateStatePath(plain));
}

// --- DATA-09 / DATA-10: the file keychain ----------------------------------

/// An allocator that records every live allocation and flags a free of
/// anything it is not holding -- a double free -- instead of corrupting the
/// heap (which, in a release build, is the SIGTRAP every command died with).
const FreeChecker = struct {
    backing: std.mem.Allocator,
    live: std.AutoHashMapUnmanaged(usize, void) = .empty,
    bad_free: bool = false,

    fn allocator(self: *FreeChecker) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *FreeChecker = @ptrCast(@alignCast(ctx));
        const p = self.backing.rawAlloc(len, alignment, ra) orelse return null;
        self.live.put(self.backing, @intFromPtr(p), {}) catch return null;
        return p;
    }
    fn resize(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const self: *FreeChecker = @ptrCast(@alignCast(ctx));
        return self.backing.rawResize(mem, alignment, new_len, ra);
    }
    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }
    fn free(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *FreeChecker = @ptrCast(@alignCast(ctx));
        if (!self.live.remove(@intFromPtr(mem.ptr))) {
            self.bad_free = true;
            return;
        }
        self.backing.rawFree(mem, alignment, ra);
    }
};

test "data-at-rest: an undecryptable file-keychain entry is FetchFailed, freed once, not a crash" {
    var sb = try Sandbox.init();
    defer sb.deinit();
    const a = testing.allocator;
    try keychain.set(a, "zcode-test-corrupt", "value");
    const blob = try sb.path("keychain/zcode-test-corrupt.bin");
    defer a.free(blob);
    const bytes = try readLines(blob);
    defer a.free(bytes);
    bytes[bytes.len - 1] ^= 0xff;
    try writeAll(blob, bytes);

    var checker: FreeChecker = .{ .backing = std.heap.page_allocator };
    defer checker.live.deinit(std.heap.page_allocator);
    try testing.expectError(keychain.Error.FetchFailed, keychain.get(checker.allocator(), "zcode-test-corrupt"));
    try testing.expect(!checker.bad_free);
}

test "data-at-rest: a damaged or missing seed is never replaced while secrets depend on it" {
    var sb = try Sandbox.init();
    defer sb.deinit();
    const a = testing.allocator;
    try keychain.set(a, "zcode-test-seed", "value");
    const seed = try sb.path("keychain.seed");
    defer a.free(seed);
    try writeAll(seed, comptime_str.repeat("x", 31));
    try testing.expectError(keychain.Error.FetchFailed, keychain.get(a, "zcode-test-seed"));
    try testing.expectError(keychain.Error.FetchFailed, keychain.set(a, "zcode-test-other", "v"));
    const after = try readLines(seed);
    defer a.free(after);
    try testing.expectEqualStrings(comptime_str.repeat("x", 31), after);

    try std.Io.Dir.cwd().deleteFile(rt.io, seed);
    try testing.expectError(keychain.Error.FetchFailed, keychain.get(a, "zcode-test-seed"));
    try testing.expect(!exists(seed));
}

test "data-at-rest: keychain_require_os_backend refuses the file store" {
    var sb = try Sandbox.init();
    defer sb.deinit();
    keychain.require_os_backend = true;
    try testing.expectError(keychain.Error.BackendUnavailable, keychain.set(testing.allocator, "zcode-test-req", "v"));
    // Linux backend with no secret-tool on PATH: no silent fallback either.
    try env.setOverride("ZCODE_KEYCHAIN_BACKEND", "linux");
    try env.setOverride("PATH", "/nonexistent-zcode-test");
    try testing.expect(std.meta.isError(keychain.set(testing.allocator, "zcode-test-req", "v")));
    const blob = try sb.path("keychain/zcode-test-req.bin");
    defer testing.allocator.free(blob);
    try testing.expect(!exists(blob));
    // Without the policy, the fallback happens, into the file store.
    keychain.require_os_backend = false;
    try keychain.set(testing.allocator, "zcode-test-req", "v");
    try testing.expect(exists(blob));
    try testing.expectEqual(keychain.Backend.file_fallback, keychain.last_store.?);
}

// --- OPS-02: concurrent first runs agree on one key -------------------------

test "data-at-rest: eight concurrent first runs end up with one seed and one session key" {
    var round: usize = 0;
    while (round < 5) : (round += 1) {
        var sb = try Sandbox.init();
        defer sb.deinit();
        const n = 8;
        var ids: [n]?at_rest.KeyId = @splat(null);
        var threads: [n]std.Thread = undefined;
        const Worker = struct {
            fn run(zhome: []const u8, out: *?at_rest.KeyId) void {
                const kr = (at_rest.load(std.heap.smp_allocator, zhome, true) catch return) orelse return;
                out.* = kr.current_id;
                at_rest.destroy(kr);
            }
        };
        for (&threads, 0..) |*t, i| t.* = try std.Thread.spawn(.{}, Worker.run, .{ sb.zhome, &ids[i] });
        for (threads) |t| t.join();
        const first = ids[0] orelse return error.TestUnexpectedResult;
        for (ids) |id| {
            const got = id orelse return error.TestUnexpectedResult;
            try testing.expectEqualSlices(u8, &first, &got);
        }
        // And the key that won is the one a later run reads.
        var s = try sb.open(true);
        defer s.deinit();
        try testing.expectEqualSlices(u8, &first, &s.keyring.?.current_id);
    }
}

test "data-at-rest: the first run with a key seals what older releases left in plaintext, and it still reads back" {
    var sb = try Sandbox.init();
    defer sb.deinit();
    const a = testing.allocator;
    var cp_id: []u8 = undefined;
    {
        // As 0.12.117 with encryption off (or any run without a key) left it.
        var s = try sb.open(false);
        defer s.deinit();
        try testing.expect(!s.hasKey());
        try s.appendTurn("sess-old", .user, "LEGACY-TURN", "");
        _ = try s.setFirstPromptIfAbsent("sess-old", "LEGACY-FIRSTPROMPT");
        try s.setAiTitle("sess-old", "LEGACY-TITLE");
        const marker = try std.fs.path.join(a, &.{ sb.work, "tracked.txt" });
        defer a.free(marker);
        try writeAll(marker, "LEGACY-WORKSPACE-FILE");
        var cp = try bundles.saveCheckpoint(a, &s, sb.work, "sess-old", "old");
        cp_id = try a.dupe(u8, cp.id);
        cp.deinit(a);
        const hp = try sb.path("history.jsonl");
        defer a.free(hp);
        try writeAll(hp, "{\"display\":\"LEGACY-HISTORY\",\"pastedContents\":{},\"timestamp\":100,\"project\":\"/repo\",\"sessionId\":\"\"}\n");
    }
    defer a.free(cp_id);
    for ([_][]const u8{ "LEGACY-FIRSTPROMPT", "LEGACY-TITLE", "LEGACY-HISTORY", "LEGACY-WORKSPACE-FILE" }) |needle| {
        try testing.expect(try treeContains(sb.zhome, needle));
    }

    var s = try sb.open(true);
    defer s.deinit();
    for ([_][]const u8{ "LEGACY-FIRSTPROMPT", "LEGACY-TITLE", "LEGACY-HISTORY", "LEGACY-WORKSPACE-FILE" }) |needle| {
        if (try treeContains(sb.zhome, needle)) {
            std.debug.print("still plaintext: {s}\n", .{needle});
            return error.TestUnexpectedResult;
        }
    }
    // The transcript itself is left as it was (plaintext records stay
    // readable), and everything sealed reads back.
    var loaded = try s.load("sess-old");
    defer loaded.deinit(a);
    try testing.expectEqualStrings("LEGACY-TURN", loaded.history[0].content);
    const fp = (try s.readFirstPrompt("sess-old")).?;
    defer a.free(fp);
    try testing.expectEqualStrings("LEGACY-FIRSTPROMPT", fp);
    const marker = try std.fs.path.join(a, &.{ sb.work, "tracked.txt" });
    defer a.free(marker);
    try writeAll(marker, "changed");
    var undo = try bundles.undoToCheckpoint(a, &s, sb.work, "sess-old", cp_id);
    defer undo.deinit(a);
    const restored = try readLines(marker);
    defer a.free(restored);
    try testing.expectEqualStrings("LEGACY-WORKSPACE-FILE", restored);
}
