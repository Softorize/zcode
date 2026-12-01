//! Gitignore helpers ported from claude-code-main/src/utils/gitignore.ts.
//!
//! Three small operations:
//!   - isPathGitignored: ask git whether a path is ignored (subprocess).
//!   - getGlobalGitignorePath: the conventional ~/.config/git/ignore path.
//!   - addFileGlobRuleToGitignore: append a `**/<file>` rule to the global
//!     gitignore, idempotently.
//!
//! All operations are best-effort: per the reference's `logError` non-fatal
//! contract, a git invocation that cannot run (git missing, not a repo, IO
//! failure) is treated as "not ignored" / "could not write" rather than an
//! error that bubbles up to the caller. The CLI must never crash because a
//! gitignore probe failed.

const std = @import("std");
const rt = @import("zcode_runtime");
const xdg = @import("xdg.zig");
const paths = @import("paths.zig");

/// True when `git check-ignore` reports `path` as ignored inside the repo at
/// `cwd`.
///
/// `git check-ignore <path>` exits:
///   0   -> path IS ignored
///   1   -> path is NOT ignored
///   128 -> fatal (not a git repo, bad args, ...)
///
/// Any non-zero exit (including 128) and any failure to spawn git is treated
/// as "not ignored" -- we fail open so a probe never blocks an action.
pub fn isPathGitignored(allocator: std.mem.Allocator, cwd: []const u8, path: []const u8) bool {
    const result = std.process.run(allocator, rt.io, .{
        .argv = &.{ "git", "check-ignore", "--quiet", path },
        .cwd = .{ .path = cwd },
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
    }) catch return false;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    return result.term == .exited and result.term.exited == 0;
}

/// Which of `candidates` git reports as ignored inside the repo at `cwd`, as a set
/// of the same slices the caller passed in (borrowed, so they must outlive
/// the returned set). Caller calls `deinit` on it.
///
/// `isPathGitignored` spawns one `git` per path, which is fine for a single
/// probe and hopeless for a search: a Grep over a few thousand files would
/// mean a few thousand processes. This asks once, over `--stdin`, which is
/// how Grep can respect .gitignore the way the docs say it does without
/// reimplementing git's pattern semantics (nested .gitignore files, negation,
/// `core.excludesFile`, `.git/info/exclude`) and getting them subtly wrong.
///
/// `--no-index` is deliberate: it asks "do the ignore rules match this
/// path?", not "is this path untracked AND ignored?". That is the question
/// ripgrep answers too -- rg knows nothing about the index and skips a
/// tracked-but-ignored file all the same.
///
/// Fails open, exactly like `isPathGitignored`: no git, not a repo, or a
/// crashed invocation yields an empty set, so a probe failure can only ever
/// mean "nothing was filtered", never "everything was".
pub fn ignoredPathSet(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    candidates: []const []const u8,
) std.StringHashMap(void) {
    var set = std.StringHashMap(void).init(allocator);
    if (candidates.len == 0) return set;

    // Index the caller's slices by their canonical form so the set ends up
    // holding THEIR pointers, not ones into git's stdout (freed before we
    // return). The key is normalized rather than raw because git does not
    // echo the pathspec spelling back unchanged -- see `normalizeKeyAlloc`.
    var by_value = std.StringHashMap([]const u8).init(allocator);
    defer {
        var kit = by_value.keyIterator();
        while (kit.next()) |k| allocator.free(k.*);
        by_value.deinit();
    }
    for (candidates) |p| {
        const key = normalizeKeyAlloc(allocator, cwd, p) catch continue;
        // A duplicate candidate spelling maps to one key; keep the first and
        // free the loser so the key set stays leak-free.
        const gop = by_value.getOrPut(key) catch {
            allocator.free(key);
            return set;
        };
        if (gop.found_existing) {
            allocator.free(key);
        } else {
            gop.value_ptr.* = p;
        }
    }

    var argv = std.array_list.Managed([]const u8).init(allocator);
    defer argv.deinit();

    var next: usize = 0;
    while (next < candidates.len) {
        argv.clearRetainingCapacity();
        // `--no-index` asks "do the ignore rules match?" rather than "is
        // this untracked and ignored?". No `-z`: git refuses it outside
        // `--stdin` ("fatal: -z only makes sense with --stdin"), so the
        // output is newline-separated. A path containing a literal newline
        // therefore cannot be matched back to its candidate and is simply
        // not filtered -- failing open on a pathological filename, which is
        // the same direction every other failure here takes.
        argv.appendSlice(&.{ "git", "check-ignore", "--no-index", "--" }) catch return set;

        // One invocation per argv-sized batch: ARG_MAX is ~1 MiB on the
        // platforms we run on, and a repo-wide search can hand us tens of
        // thousands of paths.
        var batch_bytes: usize = 0;
        while (next < candidates.len and batch_bytes < 64 * 1024) {
            argv.append(candidates[next]) catch return set;
            batch_bytes += candidates[next].len + 1;
            next += 1;
        }

        const result = std.process.run(allocator, rt.io, .{
            .argv = argv.items,
            .cwd = .{ .path = cwd },
            .stdout_limit = .limited(16 * 1024 * 1024),
            .stderr_limit = .limited(64 * 1024),
        }) catch return set;
        defer allocator.free(result.stdout);
        defer allocator.free(result.stderr);

        // 0 = some of these paths are ignored, 1 = none are, anything else =
        // git could not answer (no repo, bad args). Only exit 0 carries a
        // list; exit 1 is a clean "nothing here", and the rest fail open.
        if (result.term == .exited and result.term.exited == 1) continue;
        if (!(result.term == .exited and result.term.exited == 0)) return set;

        var it = std.mem.splitScalar(u8, result.stdout, '\n');
        while (it.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (line.len == 0) continue;
            const key = normalizeKeyAlloc(allocator, cwd, line) catch continue;
            defer allocator.free(key);
            if (by_value.get(key)) |owned| set.put(owned, {}) catch return set;
        }
    }
    return set;
}

/// The key both sides of the echo are matched on.
///
/// `git check-ignore` answers by echoing the pathspec back, but it does not
/// promise to echo the SPELLING it was handed: git 2.39 prints
/// `/repo/./a.txt` verbatim while newer git normalizes the `/./` away. Matching
/// git's output against the caller's raw slices therefore filtered nothing at
/// all on a host with a newer git -- silently, because this layer fails open,
/// so `.gitignore` simply stopped being respected (Grep's documented default,
/// and Glob's `CLAUDE_CODE_GLOB_NO_IGNORE=false`). Both sides now go through
/// one canonical form instead, so neither git's version nor the caller's path
/// spelling can decide the answer. A relative answer is resolved against the
/// repo `cwd` the question was asked in, which is what git prints it relative
/// to.
fn normalizeKeyAlloc(allocator: std.mem.Allocator, cwd: []const u8, path: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(path)) return std.fs.path.resolve(allocator, &.{path});
    return std.fs.path.resolve(allocator, &.{ cwd, path });
}

/// The conventional global gitignore path: `$HOME/.config/git/ignore`.
/// Mirrors the reference's `getGlobalGitignorePath`. Caller owns the slice.
pub fn getGlobalGitignorePath(allocator: std.mem.Allocator) ![]u8 {
    const config_home = try xdg.getConfigHome(allocator);
    defer allocator.free(config_home);
    return std.fs.path.join(allocator, &.{ config_home, "git", "ignore" });
}

/// Append a `**/<filename>` rule to the global gitignore, idempotently.
///
/// Steps (matching the reference `addFileGlobRuleToGitignore`):
///   1. If `filename` is already ignored at `cwd`, do nothing.
///   2. Ensure the global gitignore's parent dir exists.
///   3. Read the existing file (treat missing as empty), and append
///      `\n**/<filename>\n` only when that exact rule line is not already
///      present.
///
/// Best-effort: returns void and swallows IO errors after logging would be a
/// no-op here (the caller does not care whether the write succeeded -- it is a
/// convenience). The only thing we never want is to duplicate the rule.
pub fn addFileGlobRuleToGitignore(
    allocator: std.mem.Allocator,
    filename: []const u8,
    cwd: []const u8,
) void {
    // 1. Already ignored? Nothing to do.
    if (isPathGitignored(allocator, cwd, filename)) return;

    const rule = std.fmt.allocPrint(allocator, "**/{s}", .{filename}) catch return;
    defer allocator.free(rule);

    const ignore_path = getGlobalGitignorePath(allocator) catch return;
    defer allocator.free(ignore_path);

    // 2. Ensure the parent directory exists.
    if (std.fs.path.dirname(ignore_path)) |dir| {
        paths.ensureDir(dir) catch return;
    }

    // 3. Read existing contents (missing file == empty), and check for the
    //    exact rule on its own line so a second call is a no-op.
    const existing = readFileBestEffort(allocator, ignore_path) catch return;
    defer allocator.free(existing);

    if (ruleAlreadyPresent(existing, rule)) return;

    appendRule(allocator, ignore_path, existing, rule) catch return;
}

/// Read a file, returning an owned empty slice when it does not exist.
/// An oversize gitignore (over 1 MiB) yields error.StreamTooLong per the 0.16
/// readFileAlloc contract; we propagate it so we never partially overwrite a
/// pathological file.
fn readFileBestEffort(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(rt.io, path, allocator, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => allocator.alloc(u8, 0),
        else => err,
    };
}

/// True when `rule` already appears as a complete line in `contents`.
/// Splitting on '\n' and comparing trimmed lines avoids a substring false
/// positive (e.g. `**/foo` matching inside `**/foobar`).
fn ruleAlreadyPresent(contents: []const u8, rule: []const u8) bool {
    var it = std.mem.splitScalar(u8, contents, '\n');
    while (it.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (std.mem.eql(u8, trimmed, rule)) return true;
    }
    return false;
}

/// Write `existing` back with `\n<rule>\n` appended. We open for writing
/// (creating on absence) and rewrite the whole file: the global gitignore is
/// tiny, so a full rewrite is simpler and safer than a positional append.
fn appendRule(
    allocator: std.mem.Allocator,
    path: []const u8,
    existing: []const u8,
    rule: []const u8,
) !void {
    const combined = try std.fmt.allocPrint(allocator, "{s}\n{s}\n", .{ existing, rule });
    defer allocator.free(combined);
    try std.Io.Dir.cwd().writeFile(rt.io, .{ .sub_path = path, .data = combined });
}

// -- Tests ----------------------------------------------------------------

const testing = std.testing;
const test_helpers = @import("test_helpers.zig");

fn runGit(cwd: []const u8, argv: []const []const u8) !void {
    const result = try std.process.run(testing.allocator, rt.io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
    });
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    if (!(result.term == .exited and result.term.exited == 0)) return error.GitFailed;
}

test "getGlobalGitignorePath ends with .config/git/ignore" {
    if (@import("builtin").os.tag == .windows) return;
    const out = try getGlobalGitignorePath(testing.allocator);
    defer testing.allocator.free(out);
    try testing.expect(std.mem.endsWith(u8, out, "git/ignore"));
    try testing.expect(std.fs.path.isAbsolute(out));
}

test "isPathGitignored reports an ignored path as true and others false" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    runGit(cwd, &.{ "git", "init" }) catch return; // skip if git unavailable

    // A tracked file then ignored via .gitignore.
    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".gitignore", .data = "secret.txt\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "secret.txt", .data = "shh\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "keep.txt", .data = "ok\n" });

    try testing.expect(isPathGitignored(testing.allocator, cwd, "secret.txt"));
    try testing.expect(!isPathGitignored(testing.allocator, cwd, "keep.txt"));
}

test "ignoredPathSet answers for a whole candidate list in one pass" {
    // The batched form of the probe above: a Grep over a few thousand files
    // cannot afford one `git` per file, which is why this exists at all.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    runGit(cwd, &.{ "git", "init" }) catch return; // skip if git unavailable

    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".gitignore", .data = "secret.txt\nbuild/\n" });
    try tmp.dir.createDirPath(rt.io, "build");
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "secret.txt", .data = "shh\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "keep.txt", .data = "ok\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "build/out.o", .data = "bin\n" });

    const candidates = [_][]const u8{ "secret.txt", "keep.txt", "build/out.o" };
    var set = ignoredPathSet(testing.allocator, cwd, &candidates);
    defer set.deinit();

    try testing.expect(set.contains("secret.txt"));
    try testing.expect(set.contains("build/out.o"));
    try testing.expect(!set.contains("keep.txt"));

    // The set holds the CALLER's slices, so it stays valid after git's own
    // stdout is freed -- which it is, before the call returns.
    try testing.expectEqual(@as(u32, 2), set.count());
}

test "ignoredPathSet is empty for an empty candidate list" {
    var set = ignoredPathSet(testing.allocator, ".", &.{});
    defer set.deinit();
    try testing.expectEqual(@as(u32, 0), set.count());
}

test "normalizeKeyAlloc gives one key for every spelling of a path" {
    // The invariant the echo match depends on. git answers by echoing the
    // pathspec back and is free to tidy it up on the way -- 2.39 prints
    // `/repo/./a.txt` verbatim, newer git prints `/repo/a.txt` -- so the
    // caller's spelling and git's answer have to meet on a canonical form or
    // the match silently misses and nothing is filtered.
    const alloc = testing.allocator;
    const spellings = [_][]const u8{
        "/repo/a.txt",
        "/repo/./a.txt",
        "/repo//a.txt",
        "/repo/sub/../a.txt",
        "/repo/./sub/.././a.txt",
    };
    const want = try normalizeKeyAlloc(alloc, "/repo", spellings[0]);
    defer alloc.free(want);
    for (spellings) |s| {
        const got = try normalizeKeyAlloc(alloc, "/repo", s);
        defer alloc.free(got);
        try testing.expectEqualStrings(want, got);
    }

    // A relative answer is resolved against the repo the question was asked
    // in, which is what git prints it relative to.
    const rel = try normalizeKeyAlloc(alloc, "/repo", "a.txt");
    defer alloc.free(rel);
    try testing.expectEqualStrings(want, rel);
}

test "ignoredPathSet answers the same whichever way the caller spells a path" {
    // The regression this pins is invisible on a host whose git echoes the
    // pathspec verbatim, so it is written as an EQUIVALENCE rather than as a
    // single expectation: however the caller spells the path, the answer is
    // the same. `tools/glob.zig` and `tools/search_fallback.zig` both reach
    // here with `<cwd>/./<name>` spellings, because their search root is the
    // model's default `"."`.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    runGit(cwd, &.{ "git", "init" }) catch return; // skip if git unavailable

    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".gitignore", .data = "generated.txt\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "generated.txt", .data = "built\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "source.txt", .data = "written\n" });

    const plain_ignored = try std.fs.path.join(testing.allocator, &.{ cwd, "generated.txt" });
    defer testing.allocator.free(plain_ignored);
    const plain_kept = try std.fs.path.join(testing.allocator, &.{ cwd, "source.txt" });
    defer testing.allocator.free(plain_kept);
    const dotted_ignored = try std.fs.path.join(testing.allocator, &.{ cwd, "./generated.txt" });
    defer testing.allocator.free(dotted_ignored);
    const dotted_kept = try std.fs.path.join(testing.allocator, &.{ cwd, "./source.txt" });
    defer testing.allocator.free(dotted_kept);

    var plain = ignoredPathSet(testing.allocator, cwd, &.{ plain_ignored, plain_kept });
    defer plain.deinit();
    var dotted = ignoredPathSet(testing.allocator, cwd, &.{ dotted_ignored, dotted_kept });
    defer dotted.deinit();

    // Skip rather than fail if this host's git cannot answer at all: the
    // layer fails open by design, and that is not what this test is about.
    if (plain.count() == 0 and dotted.count() == 0) return error.SkipZigTest;

    try testing.expect(plain.contains(plain_ignored));
    try testing.expect(!plain.contains(plain_kept));
    try testing.expect(dotted.contains(dotted_ignored));
    try testing.expect(!dotted.contains(dotted_kept));
    try testing.expectEqual(plain.count(), dotted.count());
}

// Note: a "fails open outside a repo" test is intentionally omitted. The
// custom test runner places `testing.tmpDir` under `.zig-cache/tmp/`, which
// lives INSIDE this project's own git repo (and is itself gitignored), so a
// tmp dir is never "outside a repo" here. The fail-open path (exit 128 ->
// false) is still exercised in production; we just cannot reproduce the
// not-a-repo precondition from a tmp dir in this environment.

test "ruleAlreadyPresent matches whole lines only" {
    try testing.expect(ruleAlreadyPresent("**/foo\n**/bar\n", "**/foo"));
    try testing.expect(ruleAlreadyPresent("  **/foo  \n", "**/foo"));
    // Substring of a longer rule must NOT match.
    try testing.expect(!ruleAlreadyPresent("**/foobar\n", "**/foo"));
    try testing.expect(!ruleAlreadyPresent("", "**/foo"));
}

test "addFileGlobRuleToGitignore writes a rule and is idempotent" {
    if (@import("builtin").os.tag == .windows) return;
    const allocator = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try test_helpers.tmpDirCwd(allocator, &tmp);
    defer allocator.free(cwd);

    runGit(cwd, &.{ "git", "init" }) catch return; // skip if git unavailable

    // Point the global gitignore at the tmp dir so the test never touches the
    // real ~/.config/git/ignore. setenv is process-wide; we restore on exit.
    const prev_xdg = @import("env.zig").getOwned(allocator, "XDG_CONFIG_HOME") catch null;
    defer if (prev_xdg) |x| allocator.free(x);

    // Force getConfigHome to resolve under the tmp dir via XDG_CONFIG_HOME.
    const fake_config = try std.fs.path.joinZ(allocator, &.{ cwd, "cfg" });
    defer allocator.free(fake_config);
    _ = setenv("XDG_CONFIG_HOME", fake_config.ptr, 1);
    defer {
        if (prev_xdg) |x| {
            const restore = allocator.dupeSentinel(u8, x, 0) catch null;
            if (restore) |r| {
                _ = setenv("XDG_CONFIG_HOME", r.ptr, 1);
                allocator.free(r);
            }
        } else {
            _ = unsetenv("XDG_CONFIG_HOME");
        }
    }

    addFileGlobRuleToGitignore(allocator, "secret.env", cwd);

    const ignore_path = try getGlobalGitignorePath(allocator);
    defer allocator.free(ignore_path);

    const after_first = try readFileBestEffort(allocator, ignore_path);
    defer allocator.free(after_first);
    try testing.expect(std.mem.indexOf(u8, after_first, "**/secret.env") != null);

    // Second call must not duplicate the rule.
    addFileGlobRuleToGitignore(allocator, "secret.env", cwd);
    const after_second = try readFileBestEffort(allocator, ignore_path);
    defer allocator.free(after_second);

    const count = std.mem.count(u8, after_second, "**/secret.env");
    try testing.expectEqual(@as(usize, 1), count);
}

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;
