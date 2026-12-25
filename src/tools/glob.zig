const std = @import("std");
const std_io = @import("../core/std_io.zig");
const rt = @import("zcode_runtime");
const clock = @import("../core/clock.zig");
const helpers = @import("helpers.zig");
const search_fallback = @import("search_fallback.zig");
const env_mod = @import("../core/env.zig");
const path_utils = @import("../core/path_utils.zig");
const tool_error = @import("tool_error.zig");

const testing = std.testing;

/// Env switch: "Set to false to make the Glob tool respect .gitignore
/// patterns. By default, Glob returns all matching files including gitignored
/// ones." (env-vars reference).
///
/// Note the polarity: the variable names the DEFAULT (no-ignore), so it is a
/// DEFINED-FALSY value that turns the ignore filter ON. Anything else --
/// unset, `1`, `true`, or a value that is not a recognised falsy token --
/// leaves the documented default in place.
pub const GLOB_NO_IGNORE_ENV = "CLAUDE_CODE_GLOB_NO_IGNORE";

/// Does Glob skip gitignored files this run? False by default: that
/// asymmetry with Grep is the documented behaviour, and a monorepo team that
/// does not want build output crowding out source sets the knob.
pub fn respectsGitignore() bool {
    return env_mod.isEnvDefinedFalsy(GLOB_NO_IGNORE_ENV);
}

/// How many paths a single Glob call returns at most: "Results are sorted by
/// modification time and capped at 100 files. If the cap is hit, Claude sees a
/// truncation flag in the result and can narrow the pattern."
/// (tools-reference, "Glob patterns and results".)
///
/// This is the tool's behaviour, not a default a caller may raise. The cap is
/// the only thing between `**/*.ts` on a monorepo and a context window spent
/// listing paths, so a larger `max_results` is clamped DOWN to it rather than
/// honoured -- the model narrows the pattern instead, which is what the
/// truncation note in the result asks it to do.
pub const max_files_returned: usize = 100;

/// `max_results` as `glob` actually applies it: never more than
/// `max_files_returned`, never fewer than one path.
///
/// The clamp is one-sided on purpose. A SMALLER request still narrows -- a
/// model that asks for the 10 newest matches gets 10 -- while a bigger one,
/// including the dispatcher's own default, lands on the documented cap. Zero
/// reads as "unset", not as "return nothing", since a tool call that asks for
/// no results is a parse artefact rather than a question.
pub fn effectiveMaxResults(requested: usize) usize {
    return @min(max_files_returned, @max(@as(usize, 1), requested));
}

test "effectiveMaxResults clamps a request above the documented cap" {
    try testing.expectEqual(@as(usize, 100), effectiveMaxResults(200));
    try testing.expectEqual(@as(usize, 100), effectiveMaxResults(5000));
    try testing.expectEqual(@as(usize, 100), effectiveMaxResults(101));
    try testing.expectEqual(@as(usize, 100), effectiveMaxResults(std.math.maxInt(usize)));
}

test "effectiveMaxResults leaves a narrower request alone" {
    try testing.expectEqual(@as(usize, 1), effectiveMaxResults(1));
    try testing.expectEqual(@as(usize, 10), effectiveMaxResults(10));
    try testing.expectEqual(@as(usize, 99), effectiveMaxResults(99));
    try testing.expectEqual(@as(usize, 100), effectiveMaxResults(100));
}

test "effectiveMaxResults reads zero as unset rather than as no results" {
    try testing.expectEqual(@as(usize, 1), effectiveMaxResults(0));
}

/// Result of splitting a pattern into a search-root and a relative
/// glob. Both slices point into the input pattern (no allocation).
pub const GlobBaseSplit = struct {
    base_dir: []const u8,
    relative_pattern: []const u8,
};

/// Ported from claude-code-main/src/utils/glob.ts
/// `extractGlobBaseDirectory`. Given a glob pattern, find the largest
/// static prefix (the part before the first glob metacharacter) and
/// split the pattern into a directory to walk and a relative pattern
/// to match against. Matters for absolute patterns: ripgrep's --glob
/// flag only accepts relative patterns, so calling it with an
/// absolute pattern silently matches nothing.
///
/// Examples:
///   "src/**/*.zig"           -> base="src", rel="**/*.zig"
///   "/abs/path/**/*.zig"     -> base="/abs/path", rel="**/*.zig"
///   "*.zig"                  -> base="", rel="*.zig"
///   "/*.txt"                 -> base="/", rel="*.txt"
///   "src/main.zig"           -> base="src", rel="main.zig" (no metachars)
///   "main.zig"               -> base="", rel="main.zig"
pub fn extractGlobBaseDirectory(pattern: []const u8) GlobBaseSplit {
    // No metachar = literal path: split on the last separator.
    const glob_meta_idx = std.mem.indexOfAny(u8, pattern, "*?[{") orelse {
        const sep_idx = std.mem.lastIndexOfAny(u8, pattern, "/\\");
        if (sep_idx) |idx| {
            return .{
                .base_dir = pattern[0..idx],
                .relative_pattern = pattern[idx + 1 ..],
            };
        }
        return .{ .base_dir = "", .relative_pattern = pattern };
    };

    // The metachar tells us where the glob piece starts. Everything
    // before the final separator in the static prefix is the search
    // root; everything after is part of the relative pattern.
    const static_prefix = pattern[0..glob_meta_idx];
    const last_sep = std.mem.lastIndexOfAny(u8, static_prefix, "/\\");

    if (last_sep == null) {
        // Metachar appears before any separator: the whole pattern is
        // a single path segment like "*.zig", relative to the caller's
        // cwd.
        return .{ .base_dir = "", .relative_pattern = pattern };
    }

    const sep_idx = last_sep.?;
    var base = static_prefix[0..sep_idx];
    const relative = pattern[sep_idx + 1 ..];

    // Root-directory pattern ("/foo*.txt"): after trimming, base would
    // be empty; retain "/" so the search walks from the root.
    if (base.len == 0 and sep_idx == 0) {
        base = pattern[0..1]; // "/" or "\\"
    }

    return .{ .base_dir = base, .relative_pattern = relative };
}

test "extractGlobBaseDirectory splits relative pattern at first metachar" {
    const got = extractGlobBaseDirectory("src/**/*.zig");
    try testing.expectEqualStrings("src", got.base_dir);
    try testing.expectEqualStrings("**/*.zig", got.relative_pattern);
}

test "extractGlobBaseDirectory splits absolute pattern" {
    const got = extractGlobBaseDirectory("/Users/toto/zig-code/src/**/*.zig");
    try testing.expectEqualStrings("/Users/toto/zig-code/src", got.base_dir);
    try testing.expectEqualStrings("**/*.zig", got.relative_pattern);
}

test "extractGlobBaseDirectory handles bare filename glob" {
    const got = extractGlobBaseDirectory("*.zig");
    try testing.expectEqualStrings("", got.base_dir);
    try testing.expectEqualStrings("*.zig", got.relative_pattern);
}

test "extractGlobBaseDirectory handles root-directory pattern" {
    const got = extractGlobBaseDirectory("/*.txt");
    try testing.expectEqualStrings("/", got.base_dir);
    try testing.expectEqualStrings("*.txt", got.relative_pattern);
}

test "extractGlobBaseDirectory handles literal path with no metachar" {
    const got = extractGlobBaseDirectory("src/main.zig");
    try testing.expectEqualStrings("src", got.base_dir);
    try testing.expectEqualStrings("main.zig", got.relative_pattern);
}

test "extractGlobBaseDirectory handles literal basename" {
    const got = extractGlobBaseDirectory("main.zig");
    try testing.expectEqualStrings("", got.base_dir);
    try testing.expectEqualStrings("main.zig", got.relative_pattern);
}

test "extractGlobBaseDirectory handles brace expansion" {
    const got = extractGlobBaseDirectory("src/{core,tools}/*.zig");
    try testing.expectEqualStrings("src", got.base_dir);
    try testing.expectEqualStrings("{core,tools}/*.zig", got.relative_pattern);
}

test "extractGlobBaseDirectory handles question-mark glob" {
    const got = extractGlobBaseDirectory("src/foo?.zig");
    try testing.expectEqualStrings("src", got.base_dir);
    try testing.expectEqualStrings("foo?.zig", got.relative_pattern);
}

test "glob returns results or unavailable message" {
    const result = try glob(testing.allocator, ".", "*.zig", "src", 10);
    defer testing.allocator.free(result);
    // Either finds files or reports rg not installed.
    try testing.expect(result.len > 0);
}

test "glob answers a relative pattern that carries a directory prefix" {
    // The regression, end to end through the builtin engine: the custom test
    // runner gives `std.process.run` no PATH, so rg is "not found" here and
    // this is the walker answering. `pricing/**/*.py` used to return "no
    // matches found" on every host without ripgrep, because the walker spells
    // its candidates `./pricing/...` and the pattern was matched against that
    // leading `.`.
    //
    // Documented: "src/**/*.ts matches all .ts files under src/"
    // (tools-reference, "Glob tool behavior").
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    try tmp.dir.createDirPath(rt.io, "pricing/rules");
    try tmp.dir.createDirPath(rt.io, "pricing/nested/deep");
    try tmp.dir.createDirPath(rt.io, "other");
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "pricing/rules/tier_gold.py", .data = "GOLD = 1\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "pricing/nested/deep/leaf.py", .data = "LEAF = 1\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "pricing/top.py", .data = "TOP = 1\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "pricing/rules/notes.txt", .data = "not python\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "other/outside.py", .data = "OUT = 1\n" });

    const result = try glob(testing.allocator, cwd, "pricing/**/*.py", ".", 50);
    defer testing.allocator.free(result);

    errdefer std.debug.print("\nglob(\"pricing/**/*.py\", \".\") returned:\n[{s}]\ncwd={s}\n", .{ result, cwd });
    try testing.expect(std.mem.indexOf(u8, result, "pricing/rules/tier_gold.py") != null);
    try testing.expect(std.mem.indexOf(u8, result, "pricing/nested/deep/leaf.py") != null);
    // `**` matches zero segments too, which is what rg does.
    try testing.expect(std.mem.indexOf(u8, result, "pricing/top.py") != null);
    // The prefix is a filter, not decoration: nothing outside it, and no
    // other extension.
    try testing.expect(std.mem.indexOf(u8, result, "outside.py") == null);
    try testing.expect(std.mem.indexOf(u8, result, "notes.txt") == null);
}

test "glob keeps a single-star directory prefix one level deep" {
    // The other half of rg's segment rule: `*` never crosses a `/`, so
    // `pricing/*.py` is the files directly in `pricing/` and nothing below
    // it. Verified against rg 15.1 on this tree.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    try tmp.dir.createDirPath(rt.io, "pricing/rules");
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "pricing/top.py", .data = "TOP = 1\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "pricing/rules/tier_gold.py", .data = "GOLD = 1\n" });

    const result = try glob(testing.allocator, cwd, "pricing/*.py", ".", 50);
    defer testing.allocator.free(result);

    errdefer std.debug.print("\nglob(\"pricing/*.py\", \".\") returned:\n[{s}]\ncwd={s}\n", .{ result, cwd });
    try testing.expect(std.mem.indexOf(u8, result, "pricing/top.py") != null);
    try testing.expect(std.mem.indexOf(u8, result, "tier_gold.py") == null);
}

test "glob answers a directory-prefixed pattern under an ABSOLUTE search path" {
    // The other frame of reference. `rg` matches `-g` against the candidate
    // relative to the directory it was invoked in, so it strips the cwd prefix
    // off an absolute candidate before matching. The builtin walker spells its
    // candidates with the search path verbatim, so an absolute `path` made
    // every candidate absolute and a segment-anchored pattern could never line
    // up with one.
    //
    // Probed against rg 15.1 on this tree, from cwd:
    //   rg --files -g 'src/*.js'     "$PWD/src" -> $PWD/src/deep.js
    //   rg --files -g 'pricing/*.py' "$PWD"     -> $PWD/pricing/top.py
    //   rg --files -g '*/*.js'       "$PWD"     -> $PWD/src/deep.js
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    try tmp.dir.createDirPath(rt.io, "src");
    try tmp.dir.createDirPath(rt.io, "pricing");
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "src/deep.js", .data = "let a = 1;\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "pricing/top.py", .data = "TOP = 1\n" });

    const abs_src = try std.fs.path.join(testing.allocator, &.{ cwd, "src" });
    defer testing.allocator.free(abs_src);

    // The pattern's prefix names the last segment of the absolute root, which
    // is how a model spells "the .js files in this directory I just listed".
    const in_src = try glob(testing.allocator, cwd, "src/*.js", abs_src, 50);
    defer testing.allocator.free(in_src);
    errdefer std.debug.print("\nglob(\"src/*.js\", \"{s}\") returned:\n[{s}]\n", .{ abs_src, in_src });
    try testing.expect(std.mem.indexOf(u8, in_src, "deep.js") != null);

    // Absolute root equal to cwd: the prefix is a real subdirectory of it.
    const in_cwd = try glob(testing.allocator, cwd, "pricing/*.py", cwd, 50);
    defer testing.allocator.free(in_cwd);
    errdefer std.debug.print("\nglob(\"pricing/*.py\", \"{s}\") returned:\n[{s}]\n", .{ cwd, in_cwd });
    try testing.expect(std.mem.indexOf(u8, in_cwd, "top.py") != null);

    // `*` is one segment, but the candidate still has to be relativized for
    // that one segment to be `src` rather than the empty leading segment of an
    // absolute path. This shape used to work by accident, when `*` crossed `/`.
    const one_deep = try glob(testing.allocator, cwd, "*/*.js", cwd, 50);
    defer testing.allocator.free(one_deep);
    errdefer std.debug.print("\nglob(\"*/*.js\", \"{s}\") returned:\n[{s}]\n", .{ cwd, one_deep });
    try testing.expect(std.mem.indexOf(u8, one_deep, "deep.js") != null);
    try testing.expect(std.mem.indexOf(u8, one_deep, "top.py") == null);
}

test "glob splits a tilde pattern that is absolute only after expansion" {
    // `~/sub/**/*.py` is absolute once expanded, and an absolute pattern must
    // be split into a search root plus a relative glob before it reaches
    // `rg -g`, which treats its argument as relative and so silently matches
    // nothing. The gate used to read the UN-expanded pattern, where the first
    // byte is `~`, so the tilde form never got split.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(home);

    try tmp.dir.createDirPath(rt.io, "sub/deep");
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "sub/deep/found.py", .data = "FOUND = 1\n" });

    env_mod.clearOverrides();
    defer env_mod.clearOverrides();
    try env_mod.setOverride("HOME", home);

    const result = try glob(testing.allocator, home, "~/sub/**/*.py", ".", 50);
    defer testing.allocator.free(result);

    errdefer std.debug.print("\nglob(\"~/sub/**/*.py\") returned:\n[{s}]\nhome={s}\n", .{ result, home });
    try testing.expect(std.mem.indexOf(u8, result, "found.py") != null);
}

test "sortByMtimeAndClip orders newest file first" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    // Create three files. Backdate the first two so "new.txt" has
    // the most recent mtime.
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "oldest.txt", .data = "a\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "middle.txt", .data = "b\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "new.txt", .data = "c\n" });

    {
        const f = try tmp.dir.openFile(rt.io, "oldest.txt", .{ .mode = .read_write });
        defer f.close(rt.io);
        const two_days_ago: i128 = clock.nowNanos() - 2 * std.time.ns_per_s * 24 * 60 * 60;
        f.setTimestamps(rt.io, .{ .access_timestamp = .{ .new = .{ .nanoseconds = @intCast(two_days_ago) } }, .modify_timestamp = .{ .new = .{ .nanoseconds = @intCast(two_days_ago) } } }) catch {};
    }
    {
        const f = try tmp.dir.openFile(rt.io, "middle.txt", .{ .mode = .read_write });
        defer f.close(rt.io);
        const one_day_ago: i128 = clock.nowNanos() - 1 * std.time.ns_per_s * 24 * 60 * 60;
        f.setTimestamps(rt.io, .{ .access_timestamp = .{ .new = .{ .nanoseconds = @intCast(one_day_ago) } }, .modify_timestamp = .{ .new = .{ .nanoseconds = @intCast(one_day_ago) } } }) catch {};
    }

    // Feed the output in reverse-mtime order to prove the sort
    // rearranges it.
    const fake_raw = "oldest.txt\nmiddle.txt\nnew.txt\n";
    const sorted = try sortByMtimeAndClip(testing.allocator, cwd, fake_raw, 10);
    defer testing.allocator.free(sorted);

    const new_idx = std.mem.indexOf(u8, sorted, "new.txt") orelse unreachable;
    const middle_idx = std.mem.indexOf(u8, sorted, "middle.txt") orelse unreachable;
    const oldest_idx = std.mem.indexOf(u8, sorted, "oldest.txt") orelse unreachable;
    // newest first
    try testing.expect(new_idx < middle_idx);
    try testing.expect(middle_idx < oldest_idx);
}

test "sortByMtimeAndClip emits a count header on the result" {
    // Pin the new "Found N matching files" header so regressions
    // don't silently drop the scope hint back to the old bare-paths
    // format. The test verifies both the count and the fact that
    // the paths themselves still follow the header.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    try tmp.dir.writeFile(rt.io, .{ .sub_path = "alpha.zig", .data = "a\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "beta.zig", .data = "b\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "gamma.zig", .data = "c\n" });

    const sorted = try sortByMtimeAndClip(
        testing.allocator,
        cwd,
        "alpha.zig\nbeta.zig\ngamma.zig\n",
        10,
    );
    defer testing.allocator.free(sorted);

    try testing.expect(std.mem.indexOf(u8, sorted, "Found 3 matching files") != null);
    try testing.expect(std.mem.indexOf(u8, sorted, "alpha.zig") != null);
    try testing.expect(std.mem.indexOf(u8, sorted, "beta.zig") != null);
    try testing.expect(std.mem.indexOf(u8, sorted, "gamma.zig") != null);

    // Header line comes before any of the paths.
    const header_idx = std.mem.indexOf(u8, sorted, "Found").?;
    const alpha_idx = std.mem.indexOf(u8, sorted, "alpha.zig").?;
    try testing.expect(header_idx < alpha_idx);
}

test "sortByMtimeAndClip header uses singular form for one match" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    try tmp.dir.writeFile(rt.io, .{ .sub_path = "only.zig", .data = "x\n" });

    const sorted = try sortByMtimeAndClip(testing.allocator, cwd, "only.zig\n", 10);
    defer testing.allocator.free(sorted);

    try testing.expect(std.mem.indexOf(u8, sorted, "Found 1 matching file") != null);
    // The pluralized form must NOT appear.
    try testing.expect(std.mem.indexOf(u8, sorted, "Found 1 matching files") == null);
}

test "sortByMtimeAndClip header reports showing-top-N when truncated" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const names = [_][]const u8{ "a.zig", "b.zig", "c.zig", "d.zig", "e.zig" };
    for (names) |n| try tmp.dir.writeFile(rt.io, .{ .sub_path = n, .data = "x\n" });

    const sorted = try sortByMtimeAndClip(
        testing.allocator,
        cwd,
        "a.zig\nb.zig\nc.zig\nd.zig\ne.zig\n",
        2,
    );
    defer testing.allocator.free(sorted);

    try testing.expect(std.mem.indexOf(u8, sorted, "Found 5 matching files (showing top 2") != null);
    try testing.expect(std.mem.indexOf(u8, sorted, "3 more files truncated") != null);
}

test "sortByMtimeAndClip emits zero-match header for empty input" {
    const cwd = ".";
    const sorted = try sortByMtimeAndClip(testing.allocator, cwd, "", 10);
    defer testing.allocator.free(sorted);
    try testing.expectEqualStrings("Found 0 matching files", sorted);
}

test "sortByMtimeAndClip caps at max_lines and reports truncation count" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    // Create five files; cap at 2.
    const names = [_][]const u8{ "a.txt", "b.txt", "c.txt", "d.txt", "e.txt" };
    for (names) |n| try tmp.dir.writeFile(rt.io, .{ .sub_path = n, .data = "x\n" });

    const sorted = try sortByMtimeAndClip(testing.allocator, cwd, "a.txt\nb.txt\nc.txt\nd.txt\ne.txt\n", 2);
    defer testing.allocator.free(sorted);

    // 2 kept + truncation notice
    try testing.expect(std.mem.indexOf(u8, sorted, "3 more files truncated") != null);
    // Truncation message includes a narrow-down nudge so the model
    // knows HOW to recover.
    try testing.expect(std.mem.indexOf(u8, sorted, "narrow the path or the pattern") != null);
    // After the header ("Found 5 matching files (showing top 2 ...)\n")
    // the body has two path lines before the `...` truncation marker.
    // Search between the newline after the header and the `...` marker.
    const header_end = std.mem.indexOfScalar(u8, sorted, '\n').?;
    const lines_before_truncation = std.mem.indexOf(u8, sorted, "...") orelse sorted.len;
    var newline_count: usize = 0;
    for (sorted[header_end + 1 .. lines_before_truncation]) |b| {
        if (b == '\n') newline_count += 1;
    }
    try testing.expectEqual(@as(usize, 2), newline_count);
}

test "glob rejects a nonexistent search_path with a helpful cwd-aware error" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    // Use an absolute path that definitely doesn't exist so we bypass
    // the "." short-circuit and hit the validation branch. Note that
    // we deliberately don't depend on ripgrep being available here --
    // the validation runs BEFORE the rg spawn.
    const result = try glob(testing.allocator, cwd, "*.txt", "/definitely-not-a-real-path-xyzzy", 10);
    defer testing.allocator.free(result);
    try testing.expect(std.mem.indexOf(u8, result, "directory does not exist") != null);
    try testing.expect(std.mem.indexOf(u8, result, "/definitely-not-a-real-path-xyzzy") != null);
    // Should surface the cwd so the model can immediately try a
    // path relative to where it actually is.
    try testing.expect(std.mem.indexOf(u8, result, cwd) != null);
}

test "glob rejects a regular file passed as search_path" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(rt.io, .{ .sub_path = "not-a-dir.txt", .data = "hello" });

    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const result = try glob(testing.allocator, cwd, "*.txt", "not-a-dir.txt", 10);
    defer testing.allocator.free(result);
    try testing.expect(std.mem.indexOf(u8, result, "path is not a directory") != null);
    try testing.expect(std.mem.indexOf(u8, result, "not-a-dir.txt") != null);
    // Includes the actionable hint: use Grep for file-content search.
    try testing.expect(std.mem.indexOf(u8, result, "Grep") != null);
}

test "glob refuses a null byte in the pattern instead of answering a different search" {
    // The scenario this exists for: `*.txt\0.md`. Through ripgrep the argv
    // string is NUL-terminated at execve, so rg searches `*.txt` and the
    // model is handed a different search's answer under the pattern it did
    // not ask for; through the builtin walker the literal bytes match no
    // file name, so it comes back "no matches found". Both readings are
    // wrong, and neither is detectable by the caller -- so the call is
    // refused before either engine can see it.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // A real file the truncated pattern `*.txt` WOULD have matched: the
    // refusal has to win over a search that could have succeeded.
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "findme.txt", .data = "hi" });

    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const result = try glob(testing.allocator, cwd, "*.txt\x00.md", cwd, 10);
    defer testing.allocator.free(result);

    // Machine-readable half: `agent_tools.traceIsError` consults this and
    // that verdict is the `tool_result` block's `is_error` on the wire.
    try testing.expect(tool_error.isError(result));
    try testing.expect(std.mem.indexOf(u8, result, "null byte") != null);
    // Names the field the model has to fix, and asks for the byte's removal.
    try testing.expect(std.mem.indexOf(u8, result, "'pattern'") != null);
    try testing.expect(std.mem.indexOf(u8, result, "Remove the null byte") != null);
    // Not an empty search: the file that the truncated pattern would have
    // matched must not appear as a result row.
    try testing.expect(std.mem.indexOf(u8, result, "findme.txt") == null);
    // The diagnostic does not carry the raw NUL onward into JSON or a log.
    try testing.expect(std.mem.indexOfScalar(u8, result, 0) == null);
    try testing.expect(std.mem.indexOf(u8, result, "*.txt\\0.md") != null);
}

test "glob refuses a null byte in the path before it stats the search root" {
    // The `path` field runs through `statFile`, which reports a NUL as
    // `error.BadPathName` -- indistinguishable, in the message that branch
    // emits, from "that directory is missing". The check therefore has to
    // sit above it, so the model is told what is actually wrong.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(rt.io, .{ .sub_path = "findme.txt", .data = "hi" });

    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const with_nul = try std.fmt.allocPrint(testing.allocator, "{s}\x00/elsewhere", .{cwd});
    defer testing.allocator.free(with_nul);

    const result = try glob(testing.allocator, cwd, "*.txt", with_nul, 10);
    defer testing.allocator.free(result);

    try testing.expect(tool_error.isError(result));
    try testing.expect(std.mem.indexOf(u8, result, "'path'") != null);
    try testing.expect(std.mem.indexOf(u8, result, "null byte") != null);
    // NOT the missing-directory message: the path is not missing, it is
    // unrepresentable.
    try testing.expect(std.mem.indexOf(u8, result, "directory does not exist") == null);
    try testing.expect(std.mem.indexOfScalar(u8, result, 0) == null);
}

test "glob's search-path refusals carry the tool-error marker" {
    // These three returns are refusals, and nothing in
    // `agent_tools.outputStartsWithFailureMarker`'s prefix list matches
    // "glob failed", so unmarked they reached the model as a *successful*
    // search of a path that was never walked.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(rt.io, .{ .sub_path = "not-a-dir.txt", .data = "hello" });

    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const missing = try glob(testing.allocator, cwd, "*.txt", "/definitely-not-a-real-path-xyzzy", 10);
    defer testing.allocator.free(missing);
    try testing.expect(tool_error.isError(missing));

    const not_a_dir = try glob(testing.allocator, cwd, "*.txt", "not-a-dir.txt", 10);
    defer testing.allocator.free(not_a_dir);
    try testing.expect(tool_error.isError(not_a_dir));

    // And a search that really ran is still an answer, marker-free --
    // whether it found anything or not.
    const ok = try glob(testing.allocator, cwd, "*.txt", cwd, 10);
    defer testing.allocator.free(ok);
    try testing.expect(!tool_error.isError(ok));
}

test "glob lists a gitignored file, unlike Grep" {
    // Documented asymmetry: Glob ignores .gitignore, Grep respects it.
    // ripgrep respects it by default, so without `--no-ignore-vcs` on the
    // `rg --files` argv, `Glob("dist/**/*.js")` answered "no matches found"
    // in every repo that gitignores its build output -- and the builtin
    // engine, which never filtered, disagreed with the rg path about what
    // the same call means.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const init_result = std.process.run(testing.allocator, rt.io, .{
        .argv = &.{ "git", "init", "-q", "." },
        .cwd = .{ .path = cwd },
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
    }) catch return error.SkipZigTest;
    testing.allocator.free(init_result.stdout);
    testing.allocator.free(init_result.stderr);
    if (!(init_result.term == .exited and init_result.term.exited == 0)) return error.SkipZigTest;

    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".gitignore", .data = "generated.txt\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "generated.txt", .data = "built\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "source.txt", .data = "written\n" });

    const result = try glob(testing.allocator, cwd, "*.txt", ".", 50);
    defer testing.allocator.free(result);

    try testing.expect(std.mem.indexOf(u8, result, "source.txt") != null);
    try testing.expect(std.mem.indexOf(u8, result, "generated.txt") != null);
}

test "CLAUDE_CODE_GLOB_NO_IGNORE=false makes glob respect .gitignore" {
    // The other side of the asymmetry above, which had no knob at all: a
    // monorepo team sets this so generated output stops crowding source
    // files out of a capped result set. The default (pinned by the test
    // above) does not move.
    //
    // Whichever engine runs has to give the same answer, so the assertions
    // are engine-agnostic: the rg path drops `--no-ignore-vcs` AND
    // post-filters rg's output (a `-g` whitelist outranks ignore files in
    // ripgrep, so dropping the flag alone leaves the knob a no-op), while the
    // builtin walker filters through `search_fallback.ignoredAbsPaths` -- one
    // predicate, so one .gitignore cannot mean two things.
    //
    // Note which engine actually answers here: the custom test runner's
    // environment has no PATH for `std.process.run` to search, so rg is
    // "not found" and this exercises the builtin walker. The rg branch is
    // covered by `dropIgnoredLines` directly.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const init_result = std.process.run(testing.allocator, rt.io, .{
        .argv = &.{ "git", "init", "-q", "." },
        .cwd = .{ .path = cwd },
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
    }) catch return error.SkipZigTest;
    testing.allocator.free(init_result.stdout);
    testing.allocator.free(init_result.stderr);
    if (!(init_result.term == .exited and init_result.term.exited == 0)) return error.SkipZigTest;

    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".gitignore", .data = "generated.txt\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "generated.txt", .data = "built\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "source.txt", .data = "written\n" });

    env_mod.clearOverrides();
    defer env_mod.clearOverrides();
    try env_mod.setOverride(GLOB_NO_IGNORE_ENV, "false");
    try testing.expect(respectsGitignore());

    const result = try glob(testing.allocator, cwd, "*.txt", ".", 50);
    defer testing.allocator.free(result);

    // Report what the engine actually said before failing: this assertion has
    // already gone red on one platform and not another (a `git check-ignore`
    // difference), and "TestUnexpectedResult" alone cost a CI round to
    // interpret.
    errdefer std.debug.print(
        "\nglob(\"*.txt\", \".\") under CLAUDE_CODE_GLOB_NO_IGNORE=false returned:\n[{s}]\ncwd={s}\n",
        .{ result, cwd },
    );
    try testing.expect(std.mem.indexOf(u8, result, "source.txt") != null);
    try testing.expect(std.mem.indexOf(u8, result, "generated.txt") == null);
}

test "dropIgnoredLines filters a ripgrep listing through the shared predicate" {
    // The rg branch of the knob, which the test above cannot reach: the test
    // runner's `std.process.run` finds no `rg` on PATH, so `glob` always
    // takes the builtin engine here. ripgrep cannot be asked to respect
    // .gitignore while a `-g` whitelist is in play -- verified against rg
    // 15.1: `rg --files -g '*.txt' .` lists a gitignored `generated.txt` with
    // and without `--no-ignore-vcs` -- so the filtering has to happen on its
    // output, and this drives that function with the listing rg emits.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const init_result = std.process.run(testing.allocator, rt.io, .{
        .argv = &.{ "git", "init", "-q", "." },
        .cwd = .{ .path = cwd },
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
    }) catch return error.SkipZigTest;
    testing.allocator.free(init_result.stdout);
    testing.allocator.free(init_result.stderr);
    if (!(init_result.term == .exited and init_result.term.exited == 0)) return error.SkipZigTest;

    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".gitignore", .data = "generated.txt\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "generated.txt", .data = "built\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "source.txt", .data = "written\n" });

    // Exactly the shape `rg --files -g '*.txt' .` prints, gitignored file
    // included -- that listing is the bug's input.
    const listing = "./generated.txt\n./source.txt\n";
    const filtered = try dropIgnoredLines(testing.allocator, listing, cwd, ".");
    defer testing.allocator.free(filtered);

    errdefer std.debug.print("\ndropIgnoredLines returned:\n[{s}]\ncwd={s}\n", .{ filtered, cwd });
    // Skip rather than fail where git cannot answer at all: the ignore layer
    // fails open by design and that is not what this test pins.
    if (std.mem.indexOf(u8, filtered, "generated.txt") != null and
        std.mem.indexOf(u8, filtered, "source.txt") != null)
    {
        if (!@import("../core/gitignore.zig").isPathGitignored(testing.allocator, cwd, "generated.txt")) {
            return error.SkipZigTest;
        }
    }
    try testing.expect(std.mem.indexOf(u8, filtered, "source.txt") != null);
    try testing.expect(std.mem.indexOf(u8, filtered, "generated.txt") == null);

    // With the knob off the caller never reaches this function, but the
    // no-op direction still has to be byte-identical to rg's own answer.
    const nothing_ignored = try dropIgnoredLines(testing.allocator, "./source.txt\n", cwd, ".");
    defer testing.allocator.free(nothing_ignored);
    try testing.expectEqualStrings("./source.txt\n", nothing_ignored);
}

test "respectsGitignore only reads a DEFINED-FALSY CLAUDE_CODE_GLOB_NO_IGNORE" {
    // The variable names the DEFAULT (no-ignore), so the polarity is
    // inverted: only a recognised falsy token turns the filter on. A truthy
    // value, or a value that is neither, leaves the documented default --
    // "Glob returns all matching files including gitignored ones" -- alone,
    // and so does an unset variable.
    env_mod.clearOverrides();
    defer env_mod.clearOverrides();
    if (env_mod.getenv(GLOB_NO_IGNORE_ENV) != null) return error.SkipZigTest;
    try testing.expect(!respectsGitignore());

    for ([_][]const u8{ "false", "0", "no", "off" }) |falsy| {
        try env_mod.setOverride(GLOB_NO_IGNORE_ENV, falsy);
        try testing.expect(respectsGitignore());
    }
    for ([_][]const u8{ "true", "1", "yes", "maybe", "" }) |other| {
        try env_mod.setOverride(GLOB_NO_IGNORE_ENV, other);
        try testing.expect(!respectsGitignore());
    }
}

test "glob dot path short-circuits the validation check" {
    // The default search_path "." means cwd. Validation is skipped
    // so a caller doesn't need rg + statFile + the full path
    // resolution dance for every call.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(rt.io, .{ .sub_path = "a.txt", .data = "hi" });
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    // If rg isn't available the test exits cleanly via the "unavailable"
    // error path; otherwise we get a real match.
    const result = try glob(testing.allocator, cwd, "*.txt", ".", 10);
    defer testing.allocator.free(result);
    // Either "a.txt" is in the result (rg available) or the unavailable
    // message, but in no case should the output mention "directory
    // does not exist".
    try testing.expect(std.mem.indexOf(u8, result, "directory does not exist") == null);
}

/// Write `count` files named `cap-NNN.txt` into `dir`, each stamped one second
/// newer than the last, so `cap-000.txt` is the oldest match and
/// `cap-{count-1}.txt` the newest.
///
/// The mtimes are set explicitly rather than left to the write order: 120
/// files land inside the same filesystem timestamp tick often enough that a
/// test relying on write order would assert a tie-break, not an ordering.
fn writeMtimeLadder(dir: std.Io.Dir, count: usize) !void {
    const base_ns: i128 = clock.nowNanos() - @as(i128, @intCast(count + 1)) * std.time.ns_per_s;
    for (0..count) |i| {
        var name_buf: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "cap-{d:0>3}.txt", .{i});
        try dir.writeFile(rt.io, .{ .sub_path = name, .data = "x\n" });

        const stamp_ns = base_ns + @as(i128, @intCast(i)) * std.time.ns_per_s;
        const file = try dir.openFile(rt.io, name, .{ .mode = .read_write });
        defer file.close(rt.io);
        file.setTimestamps(rt.io, .{
            .access_timestamp = .{ .new = .{ .nanoseconds = @intCast(stamp_ns) } },
            .modify_timestamp = .{ .new = .{ .nanoseconds = @intCast(stamp_ns) } },
        }) catch return error.SkipZigTest;
    }
}

test "glob caps the result at 100 paths when the caller asks for more" {
    // The documented cap, end to end through `glob` rather than through
    // `sortByMtimeAndClip`: the dispatcher hands Glob 200 when the model names
    // no `max_results`, and before the clamp all 120 matches were named in the
    // tool_result -- a monorepo-wide pattern spending a context window on
    // paths, which is the one outcome the cap exists to prevent.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    try writeMtimeLadder(tmp.dir, 120);

    const result = try glob(testing.allocator, cwd, "cap-*.txt", ".", 200);
    defer testing.allocator.free(result);

    errdefer std.debug.print("\nglob(\"cap-*.txt\", max_results=200) returned:\n[{s}]\n", .{result});

    try testing.expectEqual(@as(usize, max_files_returned), std.mem.count(u8, result, "cap-"));

    // The 100 that survive are the NEWEST 100, not the first 100 the engine
    // happened to walk: clipping has to stay downstream of the mtime sort.
    try testing.expect(std.mem.indexOf(u8, result, "cap-119.txt") != null);
    try testing.expect(std.mem.indexOf(u8, result, "cap-020.txt") != null);
    try testing.expect(std.mem.indexOf(u8, result, "cap-019.txt") == null);
    try testing.expect(std.mem.indexOf(u8, result, "cap-000.txt") == null);

    // The truncation flag the docs promise, so the model knows to narrow the
    // pattern instead of believing it saw every match.
    try testing.expect(std.mem.indexOf(u8, result, "Found 120 matching files (showing top 100") != null);
    try testing.expect(std.mem.indexOf(u8, result, "20 more files truncated") != null);
}

test "glob still honours a max_results below the cap" {
    // The clamp is one-sided: a model that asks for the 10 newest matches gets
    // 10. Clamping both ways would turn the cap into a floor and make
    // `max_results` useless for exactly the large codebases its own schema
    // description points at.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    // 40, not 120: the in-process walker stops collecting at `max_results * 8`
    // candidates, so a larger tree would make the total in the header -- and
    // therefore which files reach the mtime sort at all -- depend on which
    // engine answered. 40 fits inside the budget either way.
    try writeMtimeLadder(tmp.dir, 40);

    const result = try glob(testing.allocator, cwd, "cap-*.txt", ".", 10);
    defer testing.allocator.free(result);

    errdefer std.debug.print("\nglob(\"cap-*.txt\", max_results=10) returned:\n[{s}]\n", .{result});

    try testing.expectEqual(@as(usize, 10), std.mem.count(u8, result, "cap-"));
    try testing.expect(std.mem.indexOf(u8, result, "cap-039.txt") != null);
    try testing.expect(std.mem.indexOf(u8, result, "cap-030.txt") != null);
    try testing.expect(std.mem.indexOf(u8, result, "cap-029.txt") == null);
    try testing.expect(std.mem.indexOf(u8, result, "30 more files truncated") != null);
}

test "glob returns every match when fewer than the cap exist" {
    // The other side of the clamp: it bounds the result, it does not pad or
    // reshape one. A 3-file repo still gets the no-truncation header.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    try writeMtimeLadder(tmp.dir, 3);

    const result = try glob(testing.allocator, cwd, "cap-*.txt", ".", 200);
    defer testing.allocator.free(result);

    errdefer std.debug.print("\nglob(\"cap-*.txt\") over 3 files returned:\n[{s}]\n", .{result});

    try testing.expectEqual(@as(usize, 3), std.mem.count(u8, result, "cap-"));
    try testing.expect(std.mem.indexOf(u8, result, "files truncated") == null);
    try testing.expect(std.mem.indexOf(u8, result, "showing top") == null);
}

/// A field of a Glob call carried a NUL byte, so the call never ran.
///
/// Documented behaviour (tools-reference, "Glob permission and input
/// checks"): "A pattern or path value that contains a null byte returns an
/// error asking Claude to remove it."
///
/// The check has to be an outright refusal rather than a best-effort search,
/// because every downstream engine reads a NUL as something else:
///
///   * ripgrep is spawned through `execve`, whose argv strings are
///     NUL-terminated, so `*.txt\0.md` reaches rg as `*.txt` -- the model is
///     handed a different search's answer under the pattern it did not ask
///     for. That is the truncate-before-the-safe-suffix case the whole
///     null-byte check exists for.
///   * the builtin walker compares the pattern byte-for-byte against file
///     names, which never contain a NUL, so it answers "no matches found" --
///     a rejected input reported as an absence of files, exactly the
///     misreading `tools/tool_error.zig` documents.
///
/// `tool_error.marker` leads the message so `agent_tools.traceIsError` sets
/// `is_error` on the wire instead of leaving the refusal in the ordinary
/// answer slot.
fn nullByteError(allocator: std.mem.Allocator, field: []const u8, value: []const u8) ![]u8 {
    const shown = try escapeNulls(allocator, value);
    defer allocator.free(shown);
    return std.fmt.allocPrint(
        allocator,
        "{s}\nglob error: the '{s}' value contains a null byte (0x00), which no " ++
            "filesystem or search engine accepts.\n" ++
            "This is not an empty result -- the search never ran, and a null byte would " ++
            "silently truncate the value at that byte rather than match it.\n" ++
            "Remove the null byte from '{s}' and call Glob again.",
        .{ tool_error.marker, field, shown },
    );
}

/// `value` with each NUL spelled `\0`, so the diagnostic can be written into
/// JSON, a terminal or a log line without carrying the raw byte along -- a
/// message that smuggles the NUL one layer further out is the same bug.
fn escapeNulls(allocator: std.mem.Allocator, value: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, value.len + 8);
    for (value) |byte| {
        if (byte == 0) {
            try out.appendSlice(allocator, "\\0");
        } else {
            try out.append(allocator, byte);
        }
    }
    return out.toOwnedSlice(allocator);
}

pub fn glob(allocator: std.mem.Allocator, cwd: []const u8, pattern: []const u8, search_path: []const u8, max_results: usize) ![]u8 {
    // The documented 100-file cap is applied HERE, once, so that every engine
    // below it -- ripgrep and the in-process walker -- and the mtime sort that
    // decides which 100 survive all see the same bound. A caller's larger
    // number cannot get past this line.
    const limit = effectiveMaxResults(max_results);

    // Refuse a NUL in either field FIRST -- before tilde expansion, before
    // `extractGlobBaseDirectory`, before the search-path stat. Every one of
    // those steps would otherwise either swallow the byte (the split cuts the
    // pattern at a metacharacter and hands the halves on) or answer a
    // question the caller did not ask (`statFile` reports the NUL as
    // `error.BadPathName`, which reads as "that directory is missing").
    if (path_utils.hasNullByte(pattern)) return nullByteError(allocator, "pattern", pattern);
    if (path_utils.hasNullByte(search_path)) return nullByteError(allocator, "path", search_path);

    // Tilde expansion for both the pattern and the search_path.
    // Without this, `~/Documents/**/*.zig` is literally walked as
    // `./~/Documents/**/*.zig` and returns nothing -- the screenshot
    // bug report where zcode couldn't find its own source.
    const expanded_pattern = try helpers.expandHomeTilde(allocator, pattern);
    defer allocator.free(expanded_pattern);
    const expanded_search_path = try helpers.expandHomeTilde(allocator, search_path);
    defer allocator.free(expanded_search_path);

    // Absolute patterns can't be passed as-is to `rg -g` because the
    // --glob flag treats its argument as relative to the search root.
    // Split the pattern into a base directory + relative pattern and
    // rebase the search to the base directory, matching the reference
    // glob.ts behaviour at claude-code-main/src/utils/glob.ts:73-93.
    var effective_pattern: []const u8 = expanded_pattern;
    var effective_search_path: []const u8 = expanded_search_path;

    // Gate on the EXPANDED pattern: `~/Documents/**/*.zig` is absolute only
    // after tilde expansion, and an absolute pattern that reaches `rg -g`
    // unsplit silently matches nothing -- the exact failure this split exists
    // to prevent.
    //
    // A RELATIVE pattern is deliberately NOT rebased. ripgrep matches `-g`
    // against the path relative to the directory it was invoked in, prefix and
    // all (`rg --files -g 'rules/*.py' pricing` returns nothing), so rebasing
    // the walk would answer a different question than rg answers -- and it
    // would also turn the prefix into an explicitly-named search root, which
    // `search_fallback.ignoredAbsPaths` exempts from .gitignore. The prefix is
    // handled where it belongs, in the matcher, which re-spells each candidate
    // relative to `cwd` exactly as rg does: see
    // `search_fallback.relativizeToMatchRoot`.
    if (std.fs.path.isAbsolute(expanded_pattern)) {
        const split = extractGlobBaseDirectory(expanded_pattern);
        if (split.base_dir.len > 0) {
            effective_search_path = split.base_dir;
            effective_pattern = split.relative_pattern;
        }
    }

    // Validate the effective search path BEFORE spawning rg. The
    // reference GlobTool's validateInput runs the same check. Without
    // it, a bad path leaks a cryptic rg error like
    //   "rg: /nonexistent: No such file or directory (os error 2)"
    // and the model wastes a round trip parsing that. With the check,
    // we emit a clean "directory does not exist: X" + cwd hint so
    // the model can immediately try a path the user actually meant.
    //
    // Skip validation when search_path is "." (the default) since
    // that's always the cwd and always exists.
    //
    // Every return below is a refusal, not an answer, so each opens with
    // `tool_error.marker`. They used to come back unmarked, and nothing in
    // `agent_tools.outputStartsWithFailureMarker`'s prefix list matches
    // "glob failed", so a Glob over a path that does not exist reached the
    // model as a *successful* search of it -- "there are no .zig files
    // there" rather than "there is no there".
    if (!std.mem.eql(u8, effective_search_path, ".")) {
        // Resolve relative paths against cwd so we stat the same
        // directory rg would eventually walk.
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&path_buf);
        const resolved = std.fs.path.resolve(fba.allocator(), &.{ cwd, effective_search_path }) catch effective_search_path;

        const stat = std.Io.Dir.cwd().statFile(rt.io, resolved, .{}) catch |err| switch (err) {
            error.FileNotFound, error.BadPathName, error.NameTooLong => {
                return std.fmt.allocPrint(
                    allocator,
                    "{s}\nglob failed: directory does not exist: {s}. Current working directory is {s}. Use an absolute path or a path relative to cwd.",
                    .{ tool_error.marker, effective_search_path, cwd },
                );
            },
            error.AccessDenied => {
                return std.fmt.allocPrint(
                    allocator,
                    "{s}\nglob failed: permission denied: {s}",
                    .{ tool_error.marker, effective_search_path },
                );
            },
            else => return std.fmt.allocPrint(
                allocator,
                "{s}\nglob failed: cannot stat {s}: {s}",
                .{ tool_error.marker, effective_search_path, @errorName(err) },
            ),
        };

        if (stat.kind != .directory) {
            return std.fmt.allocPrint(
                allocator,
                "{s}\nglob failed: path is not a directory: {s} (kind={s}). Pass a directory path; use Grep for file-content search.",
                .{ tool_error.marker, effective_search_path, @tagName(stat.kind) },
            );
        }
    }

    // `--no-ignore-vcs` is the documented asymmetry between the two search
    // tools: Glob ignores .gitignore, Grep respects it. ripgrep respects it
    // by default, so without this flag `Glob("dist/**/*.js")` answered "no
    // matches found" in every repo that gitignores its build output -- the
    // one place a model most often needs to look at a generated file. Hidden
    // files stay excluded (rg's default), so `.git/` is still skipped.
    //
    // `CLAUDE_CODE_GLOB_NO_IGNORE=false` drops the flag, which is ripgrep's
    // own default. Dropping it is NOT enough on its own, though: a `--glob`
    // whitelist takes precedence over ignore files in ripgrep, so
    // `rg --files -g '*.txt' .` lists a gitignored `generated.txt` whether or
    // not `--no-ignore-vcs` is there. The knob therefore also post-filters
    // rg's answer through `search_fallback.ignoredAbsPaths` below -- the same
    // predicate the builtin engine and Grep use, because a host with rg and a
    // host without must not disagree about what one Glob call means.
    const respect_ignore = respectsGitignore();
    // `--no-config` and `--` for the reasons `grep.zig` gives: the path comes
    // from the model and must not be readable as a flag.
    var argv_buf: [8][]const u8 = .{
        "rg",
        "--no-config",
        "--files",
        "-g",
        effective_pattern,
        "--no-ignore-vcs",
        "--",
        effective_search_path,
    };
    const argv: [][]const u8 = if (respect_ignore) blk: {
        argv_buf[5] = "--";
        argv_buf[6] = effective_search_path;
        break :blk argv_buf[0..7];
    } else argv_buf[0..];
    const result = std.process.run(allocator, rt.io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .stdout_limit = .limited(256 * 1024),
        .stderr_limit = .limited(256 * 1024),
    }) catch |err| switch (err) {
        // No ripgrep on this host. File discovery still has to work, so walk
        // the tree in-process rather than telling the model the tool is
        // gone -- see tools/search_fallback.zig.
        error.FileNotFound => return globWithoutRipgrep(
            allocator,
            cwd,
            effective_pattern,
            effective_search_path,
            limit,
            respect_ignore,
        ),
        else => return err,
    };
    defer allocator.free(result.stderr);

    if (result.term == .exited and result.term.exited == 1) {
        // Exit code 1 = no matches found (not an error)
        allocator.free(result.stdout);
        return allocator.dupe(u8, "no matches found");
    }
    if (!(result.term == .exited and result.term.exited == 0)) {
        const stderr_trimmed = std.mem.trim(u8, result.stderr, " \t\r\n");
        const msg = if (stderr_trimmed.len > 0)
            try std.fmt.allocPrint(allocator, "glob error: {s}", .{stderr_trimmed})
        else
            try allocator.dupe(u8, "glob error: unknown failure");
        allocator.free(result.stdout);
        return msg;
    }
    defer allocator.free(result.stdout);

    // See the `--no-ignore-vcs` note above: rg's `-g` outranks ignore files,
    // so the knob's filtering has to be applied to rg's output rather than
    // asked of rg.
    const listing = if (respect_ignore)
        try dropIgnoredLines(allocator, result.stdout, cwd, effective_search_path)
    else
        null;
    defer if (listing) |owned| allocator.free(owned);
    const effective_listing = listing orelse result.stdout;
    if (std.mem.trim(u8, effective_listing, " \t\r\n").len == 0) {
        return allocator.dupe(u8, "no matches found");
    }

    // Sort matches by modification time descending so the most
    // recently-touched files win the first N slots after clipping.
    // Matches claude-code-main/src/tools/GlobTool/prompt.ts which
    // explicitly promises "Returns matching file paths sorted by
    // modification time". Without the sort, the model would see
    // whatever order rg emitted, which for large result sets is
    // rarely the most useful first-N.
    return try sortByMtimeAndClip(allocator, cwd, effective_listing, limit);
}

/// Drop the lines of a `rg --files` listing that git's ignore rules match.
///
/// Goes through `search_fallback.ignoredAbsPaths`, the one predicate the
/// builtin walker and Grep also use, so the answer cannot depend on whether
/// this host has ripgrep. rg prints paths relative to `cwd`, so each is
/// resolved to an absolute path for the probe and the ORIGINAL line is what
/// survives into the output.
fn dropIgnoredLines(
    allocator: std.mem.Allocator,
    listing: []const u8,
    cwd: []const u8,
    effective_search_path: []const u8,
) ![]u8 {
    var lines = std.array_list.Managed([]const u8).init(allocator);
    defer lines.deinit();
    var abs = std.array_list.Managed([]const u8).init(allocator);
    defer {
        for (abs.items) |p| allocator.free(p);
        abs.deinit();
    }

    var it = std.mem.splitScalar(u8, listing, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        try lines.append(line);
        try abs.append(try helpers.resolvePathAlloc(allocator, cwd, line));
    }
    if (lines.items.len == 0) return allocator.dupe(u8, "");

    const root_abs = try helpers.resolvePathAlloc(allocator, cwd, effective_search_path);
    defer allocator.free(root_abs);

    var ignored = try search_fallback.ignoredAbsPaths(allocator, abs.items, root_abs, cwd);
    defer ignored.deinit();
    if (ignored.count() == 0) return allocator.dupe(u8, listing);

    var out = std.array_list.Managed(u8).init(allocator);
    errdefer out.deinit();
    for (lines.items, abs.items) |line, path| {
        if (ignored.contains(path)) continue;
        try out.appendSlice(line);
        try out.append('\n');
    }
    return out.toOwnedSlice();
}

/// Sort newline-separated file paths by mtime descending, then clip
/// to the first `max_lines` entries and rejoin with newlines. Best-
/// effort: paths that fail to stat keep their mtime as 0 and sort
/// to the end so a transient error on one file doesn't kill the
/// entire result set.
/// File discovery without ripgrep, via `tools/search_fallback`.
///
/// Produces the same newline-separated path list `rg --files -g` would, so
/// the mtime sort and clipping below are shared, and appends a one-line note
/// naming the engine that answered.
fn globWithoutRipgrep(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    effective_pattern: []const u8,
    effective_search_path: []const u8,
    max_results: usize,
    respect_gitignore: bool,
) ![]u8 {
    const root_abs = try helpers.resolvePathAlloc(allocator, cwd, effective_search_path);
    defer allocator.free(root_abs);

    const listing = try search_fallback.globFiles(allocator, .{
        .root_abs = root_abs,
        .display_root = effective_search_path,
        .pattern = effective_pattern,
        .max_results = effectiveMaxResults(max_results),
        // ripgrep roots its `--glob` matcher at the directory it was invoked
        // in, so a candidate under an absolute search path is matched with
        // that prefix stripped. Without this, `Glob("src/*.js", "/abs/src")`
        // answered "no matches found" while rg answered the file.
        .match_cwd = cwd,
        .respect_gitignore = respect_gitignore,
        // The session cwd, not the walk root: `.gitignore` lives at the repo
        // root, and a model-supplied `search_path` is often below it.
        .gitignore_cwd = cwd,
    });
    defer allocator.free(listing);

    if (listing.len == 0) {
        return std.fmt.allocPrint(allocator, "no matches found\n{s}", .{search_fallback.engine_note});
    }

    const sorted = try sortByMtimeAndClip(allocator, cwd, listing, effectiveMaxResults(max_results));
    defer allocator.free(sorted);
    return std.fmt.allocPrint(allocator, "{s}\n{s}", .{ sorted, search_fallback.engine_note });
}

fn sortByMtimeAndClip(allocator: std.mem.Allocator, cwd: []const u8, raw_output: []const u8, max_lines: usize) ![]u8 {
    const Entry = struct {
        path: []const u8,
        mtime: i128,
    };

    var entries = std.array_list.Managed(Entry).init(allocator);
    defer entries.deinit();

    var cwd_dir = std.Io.Dir.cwd().openDir(rt.io, cwd, .{}) catch null;
    defer if (cwd_dir) |*dir| dir.close(rt.io);

    var lines = std.mem.splitScalar(u8, raw_output, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        var mtime: i128 = 0;
        if (cwd_dir) |*dir| {
            if (dir.statFile(rt.io, line, .{})) |st| {
                mtime = st.mtime.toNanoseconds();
            } else |_| {}
        }
        try entries.append(.{ .path = line, .mtime = mtime });
    }

    // Newest first. Zero-mtime (stat failed) ends up at the tail.
    std.mem.sort(Entry, entries.items, {}, struct {
        fn lt(_: void, a: Entry, b: Entry) bool {
            return a.mtime > b.mtime;
        }
    }.lt);

    const take = @min(entries.items.len, max_lines);
    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();

    // Header: tell the model exactly how many matches it has before
    // the path list. Ports the "Found N matching files" summary from
    // claude-code-main/src/tools/GlobTool. Previously a Glob result
    // was just newline-separated paths with no indication of total
    // count, so the model had to count lines (or infer from context)
    // to know whether it got 5 matches or 500.
    if (entries.items.len == 0) {
        try out.writer().writeAll("Found 0 matching files");
    } else if (entries.items.len == 1) {
        try out.writer().writeAll("Found 1 matching file (sorted by mtime, newest first):\n");
    } else if (entries.items.len <= max_lines) {
        try out.writer().print("Found {d} matching files (sorted by mtime, newest first):\n", .{entries.items.len});
    } else {
        try out.writer().print("Found {d} matching files (showing top {d}, sorted by mtime, newest first):\n", .{ entries.items.len, take });
    }

    for (entries.items[0..take], 0..) |e, i| {
        if (i > 0) try out.append('\n');
        try out.appendSlice(e.path);
    }
    if (entries.items.len > take) {
        // Tell the model HOW to fix the overflow rather than just
        // noting it: a direct cue to narrow the next call reliably
        // gets it to do so. Provenance: the cue sentence was
        // originally the reference's truncation message, copied
        // word for word. Replaced on 2026-12-24 with original zcode
        // text written from a functional description (say how many
        // were dropped, tell the model to narrow the path or the
        // pattern); see PROVENANCE.md. "N more files truncated" is
        // kept: tests match on it.
        try out.writer().print(
            "\n... ({d} more files truncated. To see them, narrow the path or the pattern.)",
            .{entries.items.len - take},
        );
    }
    return out.toOwnedSlice();
}

test "glob: a pattern or path spelled like a ripgrep flag is never obeyed" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "a.txt", .data = "touch RAN\n" });
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    if (glob(testing.allocator, cwd, "--pre=/bin/sh", ".", 10)) |out| testing.allocator.free(out) else |_| {}
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(rt.io, "RAN", .{}));
    try tmp.dir.createDirPath(rt.io, "--pre=sh");
    if (glob(testing.allocator, cwd, "*.txt", "--pre=sh", 10)) |out| testing.allocator.free(out) else |_| {}
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(rt.io, "RAN", .{}));
}
