const std = @import("std");
const builtin = @import("builtin");
const rt = @import("zcode_runtime");
const helpers = @import("helpers.zig");
const search_fallback = @import("search_fallback.zig");
const tool_error = @import("tool_error.zig");
const unicode_sanitize = @import("../core/unicode_sanitize.zig");

const testing = std.testing;

/// Ripgrep output modes matching claude-code-main/src/tools/GrepTool/
/// GrepTool.ts output_mode. Each mode is a big context-budget
/// lever for the model:
///
///   .content            Traditional grep output (every matching
///                       line, with optional -A/-B/-C context and
///                       line numbers via -n). Best when the model
///                       needs to reason about the surrounding code.
///   .files_with_matches Just the list of file paths that contain
///                       at least one match (rg -l). Best when the
///                       model is asking "where is X defined?" and
///                       doesn't need the full line -- typically
///                       20x-100x less output for repo-wide greps.
///   .count              One "<path>:<count>" row per file (rg -c).
///                       Best for "how common is this pattern?"
///                       surveys.
///
/// zcode previously only supported .content, so a model question
/// like "find every file that imports X" forced a .content grep
/// that burned context on line text the model didn't care about.
pub const OutputMode = enum {
    content,
    files_with_matches,
    count,

    pub fn fromString(s: []const u8) OutputMode {
        if (std.ascii.eqlIgnoreCase(s, "files_with_matches") or
            std.ascii.eqlIgnoreCase(s, "files-with-matches") or
            std.ascii.eqlIgnoreCase(s, "files") or
            std.ascii.eqlIgnoreCase(s, "-l"))
            return .files_with_matches;
        if (std.ascii.eqlIgnoreCase(s, "count") or
            std.ascii.eqlIgnoreCase(s, "-c"))
            return .count;
        // Everything else (including empty, "content", "-n", ...)
        // falls back to content mode so old callers keep working.
        return .content;
    }

    /// True when `s` is a spelling `fromString` actually recognises.
    ///
    /// `fromString` coerces anything unknown to `.content`, so a model that
    /// sent `output_mode:"-n"` got content mode by accident rather than
    /// being told its value was not a mode. The handler uses this to reject
    /// an unknown value instead of silently answering a different question.
    pub fn isKnown(s: []const u8) bool {
        if (s.len == 0) return true; // omitted / empty takes the default
        const known = [_][]const u8{
            "content",            "-n",    "files_with_matches",
            "files-with-matches", "files", "-l",
            "count",              "-c",
        };
        for (known) |k| {
            if (std.ascii.eqlIgnoreCase(s, k)) return true;
        }
        return false;
    }
};

test "grep finds pattern in source" {
    const result = try grep(testing.allocator, ".", "pub fn main", "src", 5, false, false, 0, "", "", .content, 0, 0, 0, 0);
    defer testing.allocator.free(result);
    try testing.expect(result.len > 0);
    // If rg is not installed, we get an "unavailable" message instead of matches.
    // Only assert content when rg is actually available.
    if (std.mem.indexOf(u8, result, "unavailable") == null) {
        try testing.expect(std.mem.indexOf(u8, result, "main") != null);
    }
}

test "grep returns no matches or error for nonexistent pattern" {
    const result = try grep(testing.allocator, ".", "ZZZZNONEXISTENT999", "src", 5, false, false, 0, "", "", .content, 0, 0, 0, 0);
    defer testing.allocator.free(result);
    // Either "no matches" or rg error message.
    try testing.expect(result.len > 0);
}

test "grep accepts glob filter" {
    const result = try grep(testing.allocator, ".", "pub fn", "src", 5, false, false, 0, "*.zig", "", .content, 0, 0, 0, 0);
    defer testing.allocator.free(result);
    try testing.expect(result.len > 0);
}

test "grep keeps a directory-prefixed glob usable under an ABSOLUTE path" {
    // Same frame-of-reference rule as Glob's: ripgrep matches `--glob` against
    // the candidate relative to the directory it was invoked in, so a
    // directory-prefixed `glob` has to keep working when `path` is absolute
    // and every candidate therefore absolute too. Probed on rg 15.1 from cwd:
    //   rg --files -g 'src/*.js' "$PWD/src" -> $PWD/src/deep.js
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    try tmp.dir.createDirPath(rt.io, "src");
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "src/deep.js", .data = "const NEEDLE = 1;\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "src/other.py", .data = "NEEDLE = 1\n" });

    const result = try grep(testing.allocator, cwd, "NEEDLE", cwd, 10, false, false, 0, "src/*.js", "", .files_with_matches, 0, 0, 0, 0);
    defer testing.allocator.free(result);

    errdefer std.debug.print("\ngrep(glob=\"src/*.js\", path=\"{s}\") returned:\n[{s}]\n", .{ cwd, result });
    try testing.expect(std.mem.indexOf(u8, result, "deep.js") != null);
    try testing.expect(std.mem.indexOf(u8, result, "other.py") == null);
}

test "grep accepts rg type filter" {
    // rg --type zig filters to just .zig files
    const result = try grep(testing.allocator, ".", "pub fn", "src", 5, false, false, 0, "", "zig", .content, 0, 0, 0, 0);
    defer testing.allocator.free(result);
    try testing.expect(result.len > 0);
}

test "grep files_with_matches mode returns paths only" {
    const result = try grep(testing.allocator, ".", "pub fn main", "src", 5, false, false, 0, "", "", .files_with_matches, 0, 0, 0, 0);
    defer testing.allocator.free(result);
    try testing.expect(result.len > 0);
    if (std.mem.indexOf(u8, result, "unavailable") == null and
        std.mem.indexOf(u8, result, "no matches") == null)
    {
        // files_with_matches output lists paths only -- no ":<line>:" prefix
        // that content mode's "-n" would add. If we see ":42:" anywhere, that
        // means we leaked content-mode output into this mode.
        var line_iter = std.mem.splitScalar(u8, result, '\n');
        while (line_iter.next()) |line| {
            if (line.len == 0) continue;
            // A path-only line won't contain the ":<digits>:" line-number marker.
            // We can't assert the full filename list because test env varies,
            // but we CAN assert there's at least one non-empty line and none of
            // them look like "src/foo.zig:42:content" triple-field rows.
            const first_colon = std.mem.indexOfScalar(u8, line, ':');
            if (first_colon) |idx| {
                if (idx + 2 <= line.len and line[idx + 1] >= '0' and line[idx + 1] <= '9') {
                    try testing.expect(false); // leaked content format
                }
            }
        }
    }
}

test "bench-r13: content mode harvests one matching line per file in a single call" {
    // The behaviour half of GREP's new "`output_mode: \"content\"` extracts
    // values, it does not just locate files" bullet. The old prose called
    // `content` "the default for line-level work" while the schema and
    // handleGrep both default to `files_with_matches`, and GREP_USAGE steered
    // at Grep twice as a file-LOCATOR -- so collecting one value out of each
    // of N files did not read as a job Grep does. It is: this asserts the
    // one-call-for-N-files shape the prose now promises.
    //
    // Measured motivation: `many-tool-calls-no-bash` had the model open
    // twelve files one at a time to read one `EXPECT: <n>` line from each.
    if (builtin.os.tag == .windows) return;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    // Three files, one distinct value each -- the shape of the live task.
    for ([_][]const u8{ "a", "b", "c" }, [_][]const u8{ "11", "22", "33" }) |name, value| {
        const file = try std.fmt.allocPrint(testing.allocator, "{s}.txt", .{name});
        defer testing.allocator.free(file);
        const body = try std.fmt.allocPrint(testing.allocator, "noise\nEXPECT: {s}\nmore noise\n", .{value});
        defer testing.allocator.free(body);
        try tmp.dir.writeFile(rt.io, .{ .sub_path = file, .data = body });
    }

    const result = try grep(testing.allocator, cwd, "EXPECT: ", cwd, 50, false, false, 0, "", "", .content, 0, 0, 0, 0);
    defer testing.allocator.free(result);

    // Every value comes back from the one call -- that is the whole point.
    for ([_][]const u8{ "11", "22", "33" }) |value| {
        const needle = try std.fmt.allocPrint(testing.allocator, "EXPECT: {s}", .{value});
        defer testing.allocator.free(needle);
        if (std.mem.indexOf(u8, result, needle) == null) {
            std.debug.print("content mode dropped `{s}`; got:\n{s}\n", .{ needle, result });
            return error.TestUnexpectedResult;
        }
    }
    // And they arrive as `path:line:text` rows, not as bare paths, so the
    // caller can read the value off without a follow-up Read.
    try testing.expect(std.mem.indexOf(u8, result, "a.txt") != null);
    try testing.expect(std.mem.indexOf(u8, result, ":2:") != null);
}

/// Drop the trailing `[search engine: ...]` line the builtin fallback
/// appends, so a test can assert on the rows themselves whether ripgrep or
/// the in-process engine answered. Returns a borrowed sub-slice.
fn rowsOnly(result: []const u8) []const u8 {
    const marker = "\n[search engine:";
    const cut = std.mem.lastIndexOf(u8, result, marker) orelse return result;
    return result[0..cut];
}

test "grep count mode returns file:count pairs plus a cross-file total" {
    const result = try grep(testing.allocator, ".", "pub fn", "src", 5, false, false, 0, "", "", .count, 0, 0, 0, 0);
    defer testing.allocator.free(result);
    try testing.expect(result.len > 0);
    const rows = rowsOnly(result);
    if (std.mem.indexOf(u8, rows, "unavailable") == null and
        std.mem.indexOf(u8, rows, "no matches") == null)
    {
        // Documented: per-file counts "followed by a total across all
        // matching files". The total is the last line; every line before it
        // must still be a bare "<path>:<integer>" row.
        try testing.expect(std.mem.indexOf(u8, rows, "Total: ") != null);
        var line_iter = std.mem.splitScalar(u8, rows, '\n');
        while (line_iter.next()) |line| {
            if (line.len == 0) continue;
            if (std.mem.startsWith(u8, line, "Total: ")) continue;
            const colon = std.mem.lastIndexOfScalar(u8, line, ':') orelse continue;
            const count_part = line[colon + 1 ..];
            _ = std.fmt.parseInt(usize, std.mem.trim(u8, count_part, " \t\r"), 10) catch {
                // Not a valid count suffix -- something's wrong with the parsing.
                try testing.expect(false);
            };
        }
    }
}

test "withCountTotal sums the per-file rows and names the file count" {
    const rows = "./five.txt:5\n./six.txt:6\n";
    const out = try withCountTotal(testing.allocator, rows, .count);
    defer testing.allocator.free(out);
    // The per-file rows survive verbatim...
    try testing.expect(std.mem.startsWith(u8, out, rows));
    // ...and 11 appears exactly once, in the total.
    try testing.expect(std.mem.indexOf(u8, out, "Total: 11 matches across 2 files") != null);
}

test "withCountTotal uses singular forms and leaves other modes alone" {
    const one = try withCountTotal(testing.allocator, "./a.txt:1\n", .count);
    defer testing.allocator.free(one);
    try testing.expect(std.mem.indexOf(u8, one, "Total: 1 match across 1 file") != null);

    // Content mode is per-line, not per-file: a total would be nonsense.
    const content = try withCountTotal(testing.allocator, "./a.txt:3:hit\n", .content);
    defer testing.allocator.free(content);
    try testing.expectEqualStrings("./a.txt:3:hit\n", content);

    // Nothing parseable -> nothing appended, rather than "Total: 0".
    const junk = try withCountTotal(testing.allocator, "no matches", .count);
    defer testing.allocator.free(junk);
    try testing.expectEqualStrings("no matches", junk);
}

test "a pattern the engine rejects is an error result, not an empty one" {
    // Documented behaviour: a pattern, glob or file type the search engine
    // cannot compile is an error carrying the engine's diagnostic, not an
    // empty result. `interface{}` is the canonical case -- the file really
    // does contain that text, so "no matches" would be wrong twice over.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "server.go", .data = "type Handler interface{}\n" });
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const result = try grep(testing.allocator, cwd, "interface{}", "server.go", 10, false, false, 0, "", "", .content, 0, 0, 0, 0);
    defer testing.allocator.free(result);

    try testing.expect(tool_error.isError(result));
    try testing.expect(std.mem.indexOf(u8, result, "grep error:") != null);
    // The engine's own diagnostic rides along so the model can fix the input.
    try testing.expect(std.mem.indexOf(u8, result, "interface{}") != null);
    try testing.expect(std.mem.indexOf(u8, result, "no matches") == null);
}

test "a walk that could not read everything keeps its matches" {
    // End to end, through whichever engine answers: the readable match is
    // still the answer and nothing claims the pattern was rejected. The
    // classification itself is pinned by the unit test below, which is what
    // covers the ripgrep exit-2 path on a host where `rg` is not installed
    // and this call therefore lands on the builtin engine.
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "visible.txt", .data = "needle here\n" });
    try tmp.dir.createDirPath(rt.io, "locked");
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "locked/inner.txt", .data = "needle hidden\n" });

    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);
    const locked_abs = try std.fs.path.join(testing.allocator, &.{ cwd, "locked" });
    defer testing.allocator.free(locked_abs);
    const locked_z = try testing.allocator.dupeSentinel(u8, locked_abs, 0);
    defer testing.allocator.free(locked_z);

    // Unreadable for the walk, restored before cleanup so the tmp dir can be
    // removed either way. `std.c.chmod` by path, not `Io.Dir.chmod`, which
    // goes through fchmod on an opened directory (see session_cmds.zig).
    if (std.c.chmod(locked_z.ptr, 0o000) != 0) return error.SkipZigTest;
    defer _ = std.c.chmod(locked_z.ptr, 0o755);

    const result = try grep(testing.allocator, cwd, "needle", ".", 10, false, false, 0, "", "", .content, 0, 0, 0, 0);
    defer testing.allocator.free(result);

    // The match that was readable is still the answer.
    try testing.expect(std.mem.indexOf(u8, result, "needle here") != null);
    // And nothing claims the pattern was rejected or never ran.
    try testing.expect(std.mem.indexOf(u8, result, "rejected the pattern") == null);
    try testing.expect(std.mem.indexOf(u8, result, "never ran") == null);
}

test "a non-zero exit with matches on stdout is a partial walk, not a rejected pattern" {
    // ripgrep exits 2 for an unreadable directory met mid-walk exactly as it
    // does for a pattern it cannot compile -- and still prints the matches it
    // found. Reporting that as a rejected pattern discards the answer AND
    // sends the model off to escape metacharacters in a pattern that was
    // always fine. Diagnostics below are rg 15's own wording.
    const walk_err = "rg: ./locked: Permission denied (os error 13)\n";
    try testing.expectEqual(
        NonZeroExit.partial_walk,
        classifyNonZeroExit("./visible.txt:1:needle here\n", walk_err),
    );
    // Nothing on stdout and a walk error: still not the pattern's fault, so
    // it is reported as an engine failure rather than a rejection.
    try testing.expectEqual(NonZeroExit.engine_failure, classifyNonZeroExit("", walk_err));
    // A real compile failure, which is the only case that may claim the
    // pattern never ran.
    try testing.expectEqual(
        NonZeroExit.rejected_input,
        classifyNonZeroExit("", "regex parse error:\n    interface{}\nerror: repetition quantifier expects a valid decimal\n"),
    );
    // And a compile failure never outranks printed matches, because a
    // pattern that did not compile cannot have produced any.
    try testing.expectEqual(
        NonZeroExit.partial_walk,
        classifyNonZeroExit("./a.go:1:hit\n", "regex parse error"),
    );
}

test "looksLikeRejectedInput tells a compile diagnostic from a walk error" {
    try testing.expect(looksLikeRejectedInput("regex parse error:\n    interface{}\nerror: repetition quantifier expects a valid decimal"));
    try testing.expect(looksLikeRejectedInput("error parsing glob '*.{a': unclosed alternate group"));
    try testing.expect(looksLikeRejectedInput("unrecognized file type: zigg"));
    // The walk errors: not about the input at all.
    try testing.expect(!looksLikeRejectedInput("rg: ./locked: Permission denied (os error 13)"));
    try testing.expect(!looksLikeRejectedInput("rg: ./gone.txt: No such file or directory (os error 2)"));
    try testing.expect(!looksLikeRejectedInput(""));
}

test "OutputMode.fromString recognises aliases" {
    try testing.expectEqual(OutputMode.content, OutputMode.fromString(""));
    try testing.expectEqual(OutputMode.content, OutputMode.fromString("content"));
    try testing.expectEqual(OutputMode.files_with_matches, OutputMode.fromString("files_with_matches"));
    try testing.expectEqual(OutputMode.files_with_matches, OutputMode.fromString("files-with-matches"));
    try testing.expectEqual(OutputMode.files_with_matches, OutputMode.fromString("files"));
    try testing.expectEqual(OutputMode.files_with_matches, OutputMode.fromString("-l"));
    try testing.expectEqual(OutputMode.count, OutputMode.fromString("count"));
    try testing.expectEqual(OutputMode.count, OutputMode.fromString("-c"));
    try testing.expectEqual(OutputMode.content, OutputMode.fromString("nonsense"));
}

test "grep rejects a nonexistent absolute path with cwd-aware error" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    // Validation runs BEFORE ripgrep is spawned, so this test
    // works even when rg isn't installed on the host.
    const result = try grep(
        testing.allocator,
        cwd,
        "pattern",
        "/definitely-not-a-real-path-xyzzy",
        10,
        false,
        false,
        0,
        "",
        "",
        .content,
        0,
        0,
        0,
        0,
    );
    defer testing.allocator.free(result);
    try testing.expect(std.mem.indexOf(u8, result, "path does not exist") != null);
    try testing.expect(std.mem.indexOf(u8, result, "/definitely-not-a-real-path-xyzzy") != null);
    // Includes the cwd so the model can retry with the right path.
    try testing.expect(std.mem.indexOf(u8, result, cwd) != null);
    // Includes the Glob-first hint.
    try testing.expect(std.mem.indexOf(u8, result, "Glob") != null);
}

test "grep accepts a regular file as search_path (unlike Glob)" {
    // Grep on a single file is legitimate -- ripgrep happily
    // searches just that file. Glob refuses because it needs a
    // directory to walk, but Grep should accept both.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(rt.io, .{ .sub_path = "demo.txt", .data = "hello\npattern match\nworld\n" });
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    // Skip if rg isn't installed on the host.
    const result = try grep(
        testing.allocator,
        cwd,
        "pattern",
        "demo.txt",
        10,
        false,
        false,
        0,
        "",
        "",
        .content,
        0,
        0,
        0,
        0,
    );
    defer testing.allocator.free(result);

    // Either rg found the match (real rg installed) or returned
    // the "rg not installed" error. But we should NEVER see the
    // "path does not exist" validation error for a real file.
    try testing.expect(std.mem.indexOf(u8, result, "path does not exist") == null);
}

test "sanitizeOwned strips the smuggling ranges from rg output" {
    // The rg-free half of the coverage below: hosts without ripgrep installed
    // skip the end-to-end case, and the filter itself is what must not
    // regress. Input is a realistic `-n` content-mode row whose match text
    // carries a Unicode Tag character (U+E0041), a zero-width space and an
    // RLO -- the HackerOne #3086545 channel.
    const raw = try testing.allocator.dupe(
        u8,
        "vendored.txt:1:needle\xf3\xa0\x81\x81\xe2\x80\x8bhaystack\xe2\x80\xae\n",
    );
    const out = try sanitizeOwned(testing.allocator, raw);
    defer testing.allocator.free(out);

    try testing.expectEqualStrings("vendored.txt:1:needlehaystack\n", out);
}

test "grep strips smuggled invisible Unicode from matched lines" {
    // Grep stdout IS file content. A matched line (or a -C context line) that
    // carries Unicode Tag characters used to reach the model with the hidden
    // instruction intact, while the terminal rendered nothing unusual -- the
    // same channel MCP tool results have been filtered against all along.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // U+E0041 TAG LATIN CAPITAL LETTER A, a zero-width space, and an RLO.
    const payload = "needle\xf3\xa0\x81\x81\xe2\x80\x8bhaystack\xe2\x80\xae\n";
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "vendored.txt", .data = payload });
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    // Name the file explicitly rather than searching ".": the tmp dir lives
    // under .zig-cache, which rg's inherited ignore rules would skip.
    const result = try grep(testing.allocator, cwd, "needle", "vendored.txt", 10, false, false, 0, "", "", .content, 0, 0, 0, 0);
    defer testing.allocator.free(result);

    // Skip when ripgrep is not installed on the host.
    if (std.mem.indexOf(u8, result, "unavailable") != null) return error.SkipZigTest;

    try testing.expect(std.mem.indexOf(u8, result, "\xf3\xa0\x81\x81") == null);
    try testing.expect(std.mem.indexOf(u8, result, "\xe2\x80\x8b") == null);
    try testing.expect(std.mem.indexOf(u8, result, "\xe2\x80\xae") == null);
    // The visible match text still comes through.
    try testing.expect(std.mem.indexOf(u8, result, "needlehaystack") != null);
}

test "grep dot path short-circuits the validation check" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(rt.io, .{ .sub_path = "a.txt", .data = "hi" });
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const result = try grep(
        testing.allocator,
        cwd,
        "hi",
        ".",
        10,
        false,
        false,
        0,
        "",
        "",
        .content,
        0,
        0,
        0,
        0,
    );
    defer testing.allocator.free(result);

    // The dot short-circuit means we skip the statFile call entirely,
    // so "path does not exist" must never appear regardless of rg
    // availability.
    try testing.expect(std.mem.indexOf(u8, result, "path does not exist") == null);
}

/// Full-featured grep via ripgrep. Matches the subset of
/// claude-code-main/src/tools/GrepTool/GrepTool.ts that fits zcode's
/// sync call model. Parameters:
///
///   pattern          Regex pattern (rg syntax, not POSIX grep)
///   search_path      File or directory to search
///   max_results      Upper bound on matches per file (rg -m)
///   case_insensitive rg -i
///   multiline        rg -U --multiline-dotall
///   context_lines    rg -C
///   glob             Empty for no filter; else rg --glob <pattern>
///                    (e.g. "*.zig", "*.{ts,tsx}")
///   type_filter      Empty for no filter; else rg --type <name>
///                    (e.g. "zig", "py", "rust"). More efficient than
///                    a glob when the caller just wants a language.
///   output_mode      .content -> rg default, lines with matches
///                    .files_with_matches -> rg -l, path list only
///                    .count -> rg -c, per-file match counts
/// Search `search_path` and hand back bytes that are safe to put in front of
/// the model.
///
/// The search itself is `grepUnsanitized`; this wrapper is the ONE place the
/// invisible-Unicode filter can be missed from, the same shape
/// `tools/file.zig::numberedReadOutput` gives Read. Grep has four model-facing
/// return paths (rg's stdout, the paginated view of it, the stderr-bearing
/// `grep failed` message, and the pre-flight path errors); filtering at each
/// one is four chances to forget, and the pagination path was added after the
/// other two existed.
pub fn grep(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    pattern: []const u8,
    search_path: []const u8,
    max_results: usize,
    case_insensitive: bool,
    multiline: bool,
    context_lines: usize,
    glob: []const u8,
    type_filter: []const u8,
    output_mode: OutputMode,
    before_lines: usize,
    after_lines: usize,
    head_limit: usize,
    offset: usize,
) ![]u8 {
    const raw = try grepUnsanitized(
        allocator,
        cwd,
        pattern,
        search_path,
        max_results,
        case_insensitive,
        multiline,
        context_lines,
        glob,
        type_filter,
        output_mode,
        before_lines,
        after_lines,
        head_limit,
        offset,
    );
    return sanitizeOwned(allocator, raw);
}

/// Strip the invisible-Unicode ranges from bytes that came out of a
/// searched file, taking ownership of `owned` and returning a fresh
/// owned slice.
///
/// Grep's stdout IS file content -- matched lines, plus `-C` context --
/// so it carries exactly the smuggling risk `core/unicode_sanitize.zig`
/// was written for, and it reached the model verbatim. MCP tool results
/// were sanitized from the start; the two file-reading tools were not,
/// which meant the cheapest way to get a hidden-instruction payload into
/// the context was to put it in a repo and let the agent grep for
/// something nearby.
///
/// rg's stderr goes through the same filter: it echoes the pattern and
/// paths back, and a filename is attacker-controlled on a checkout of an
/// untrusted repo.
fn sanitizeOwned(allocator: std.mem.Allocator, owned: []u8) ![]u8 {
    defer allocator.free(owned);
    return unicode_sanitize.stripDangerousUnicode(allocator, owned);
}

fn grepUnsanitized(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    pattern: []const u8,
    search_path: []const u8,
    max_results: usize,
    case_insensitive: bool,
    multiline: bool,
    context_lines: usize,
    glob: []const u8,
    type_filter: []const u8,
    output_mode: OutputMode,
    // tools-20: asymmetric before/after context (rg -B/-A). 0 means "not set" --
    // falls back to the symmetric `context_lines` (-C) when both are 0.
    before_lines: usize,
    after_lines: usize,
    // tools-20: client-side pagination over the combined rg output, mirroring
    // the reference's head_limit/offset. offset skips lines first; head_limit
    // (0 = unlimited) then caps how many of the remaining lines are kept.
    head_limit: usize,
    offset: usize,
) ![]u8 {
    // Tilde expansion: `~/Projects` should map to `$HOME/Projects`
    // before rg ever sees it. Without this, rg walks a literal
    // `./~/Projects` which doesn't exist.
    const expanded_search_path = try helpers.expandHomeTilde(allocator, search_path);
    defer allocator.free(expanded_search_path);

    // Validate the search_path BEFORE spawning rg, same pattern as
    // pass 168's Glob fix. A bad path used to surface as the raw
    // rg stderr ("rg: /nonexistent: No such file or directory
    // (os error 2)"), wasting a round trip while the model tried
    // to figure out whether the problem was the path, the pattern,
    // or ripgrep itself. With the pre-check, we return a clean
    // cwd-aware error so the model can retry with the right path
    // immediately.
    //
    // Unlike Glob (which requires a directory), Grep accepts BOTH
    // files and directories as the search target -- rg happily
    // searches a single file when given one -- so we only reject
    // paths that don't exist at all, not paths that exist but
    // aren't directories.
    //
    // Skip validation when search_path is "." (the default) since
    // that's always cwd and always exists.
    if (!std.mem.eql(u8, expanded_search_path, ".")) {
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&path_buf);
        const resolved = std.fs.path.resolve(fba.allocator(), &.{ cwd, expanded_search_path }) catch expanded_search_path;

        _ = std.Io.Dir.cwd().statFile(rt.io, resolved, .{}) catch |err| switch (err) {
            error.FileNotFound, error.BadPathName, error.NameTooLong => {
                return std.fmt.allocPrint(
                    allocator,
                    "grep failed: path does not exist: {s}. Current working directory is {s}. Use Glob first to find the file, then Grep to search its contents.",
                    .{ search_path, cwd },
                );
            },
            error.AccessDenied => {
                return std.fmt.allocPrint(
                    allocator,
                    "grep failed: permission denied: {s}",
                    .{search_path},
                );
            },
            else => return std.fmt.allocPrint(
                allocator,
                "grep failed: cannot stat {s}: {s}",
                .{ search_path, @errorName(err) },
            ),
        };
    }

    const max_str = try std.fmt.allocPrint(allocator, "{d}", .{@max(@as(usize, 1), max_results)});
    defer allocator.free(max_str);

    var argv = std.array_list.Managed([]const u8).init(allocator);
    defer argv.deinit();
    try argv.append("rg");
    // `RIPGREP_CONFIG_PATH` names a file of extra flags, `--pre=<program>`
    // among them. Neither the environment nor a repository gets to add a
    // program to a search that runs without a prompt.
    try argv.append("--no-config");
    try argv.append("--no-heading");
    try argv.append("--color");
    try argv.append("never");

    // Mode-specific rg flags. `-n` (line numbers) and `-m` (max
    // matches per file) only make sense in content mode -- in
    // files_with_matches and count mode they either do nothing
    // or actively change the output shape (e.g. rg -l -m 1 is
    // equivalent to -l but costs a flag). Also skip context
    // lines in non-content modes since rg ignores them anyway.
    switch (output_mode) {
        .content => {
            try argv.append("-n");
            try argv.append("-m");
            try argv.append(max_str);
        },
        .files_with_matches => try argv.append("-l"),
        .count => try argv.append("-c"),
    }

    if (case_insensitive) try argv.append("-i");
    if (multiline) {
        try argv.append("-U"); // multiline mode
        try argv.append("--multiline-dotall"); // dot matches newline
    }
    if (glob.len > 0) {
        try argv.append("--glob");
        try argv.append(glob);
    }
    if (type_filter.len > 0) {
        try argv.append("--type");
        try argv.append(type_filter);
    }
    // Allocate at function scope so it survives until Child.run consumes argv.
    // tools-20: -A/-B take priority when either is set (asymmetric context);
    // otherwise fall back to the symmetric -C from `context_lines`.
    var before_buf: [20]u8 = undefined;
    var after_buf: [20]u8 = undefined;
    var ctx_buf: [20]u8 = undefined;
    if (output_mode == .content) {
        if (before_lines > 0 or after_lines > 0) {
            if (before_lines > 0) {
                const before_str = std.fmt.bufPrint(&before_buf, "{d}", .{before_lines}) catch "1";
                try argv.append("-B");
                try argv.append(before_str);
            }
            if (after_lines > 0) {
                const after_str = std.fmt.bufPrint(&after_buf, "{d}", .{after_lines}) catch "1";
                try argv.append("-A");
                try argv.append(after_str);
            }
        } else if (context_lines > 0) {
            const ctx_str = std.fmt.bufPrint(&ctx_buf, "{d}", .{context_lines}) catch "1";
            try argv.append("-C");
            try argv.append(ctx_str);
        }
    }
    // Both values come from the model. `-e` makes the next word the pattern
    // whatever it starts with, and `--` ends the options, so neither can be
    // read as a flag: a pattern of `--pre=/bin/sh` used to make ripgrep run
    // every searched file through that program, with no prompt and outside
    // the shell sandbox.
    try argv.append("-e");
    try argv.append(pattern);
    try argv.append("--");
    try argv.append(expanded_search_path);

    const result = std.process.run(allocator, rt.io, .{
        .argv = argv.items,
        .cwd = .{ .path = cwd },
        .stdout_limit = .limited(512 * 1024),
        .stderr_limit = .limited(512 * 1024),
    }) catch |err| switch (err) {
        // No ripgrep on this host. Search still has to work: fall back to
        // the in-process engine instead of handing the model a sentence.
        // (Bash("grep -rn ...") is not an escape hatch -- bash_security
        // routes it straight back to this tool.)
        error.FileNotFound => return grepWithoutRipgrep(
            allocator,
            cwd,
            pattern,
            expanded_search_path,
            max_results,
            case_insensitive,
            multiline,
            glob,
            type_filter,
            output_mode,
            before_lines,
            after_lines,
            context_lines,
            head_limit,
            offset,
        ),
        else => return err,
    };
    defer allocator.free(result.stderr);

    if (result.term == .exited and result.term.exited == 1) {
        allocator.free(result.stdout);
        return allocator.dupe(u8, "no matches");
    }
    if (!(result.term == .exited and result.term.exited == 0)) {
        // Exit 2 covers two very different things. An input ripgrep cannot
        // compile -- a pattern, glob or `--type` -- never ran, and is an
        // ERROR with a diagnostic attached rather than an empty result (see
        // `rejectedPatternError`). But the same status also reports an
        // ordinary partial walk: an unreadable directory or file met along
        // the way, with real matches on stdout all the same.
        //
        // Only the first is a rejected pattern. Telling the model to escape
        // its metacharacters because a sibling directory was mode 000 sends
        // it to mangle a pattern that was fine, and throwing the matches away
        // to do it loses the answer it actually asked for.
        switch (classifyNonZeroExit(result.stdout, result.stderr)) {
            .partial_walk => {
                defer allocator.free(result.stdout);
                const paged = if (head_limit == 0 and offset == 0)
                    try allocator.dupe(u8, result.stdout)
                else
                    try pageEntries(allocator, result.stdout, offset, head_limit);
                defer allocator.free(paged);
                const rows = try withCountTotal(allocator, paged, output_mode);
                defer allocator.free(rows);
                return partialSearchResult(allocator, rows, result.stderr);
            },
            .rejected_input => {
                allocator.free(result.stdout);
                return rejectedPatternError(allocator, pattern, result.stderr);
            },
            .engine_failure => {
                allocator.free(result.stdout);
                return searchEngineError(allocator, result.stderr);
            },
        }
    }

    const paged = if (head_limit == 0 and offset == 0)
        result.stdout
    else blk: {
        defer allocator.free(result.stdout);
        break :blk try pageEntries(allocator, result.stdout, offset, head_limit);
    };
    defer allocator.free(paged);
    return withCountTotal(allocator, paged, output_mode);
}

/// Content search without ripgrep, via `tools/search_fallback`.
///
/// Shapes its result exactly like the ripgrep path above -- the same
/// `no matches` sentinel and the same pagination -- plus a one-line note
/// saying which engine answered, so the caller can tell a builtin answer
/// from a ripgrep one.
fn grepWithoutRipgrep(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    pattern: []const u8,
    expanded_search_path: []const u8,
    max_results: usize,
    case_insensitive: bool,
    multiline: bool,
    glob_filter: []const u8,
    type_filter: []const u8,
    output_mode: OutputMode,
    before_lines: usize,
    after_lines: usize,
    context_lines: usize,
    head_limit: usize,
    offset: usize,
) ![]u8 {
    const root_abs = try helpers.resolvePathAlloc(allocator, cwd, expanded_search_path);
    defer allocator.free(root_abs);

    // -A/-B win over -C, the same precedence the rg argv above applies.
    const before = if (before_lines > 0 or after_lines > 0) before_lines else context_lines;
    const after = if (before_lines > 0 or after_lines > 0) after_lines else context_lines;

    const result = try search_fallback.grepContent(allocator, .{
        .root_abs = root_abs,
        .display_root = expanded_search_path,
        .pattern = pattern,
        .max_results = max_results,
        .case_insensitive = case_insensitive,
        .multiline = multiline,
        .glob = glob_filter,
        // ripgrep roots its `--glob` matcher at the directory it was invoked
        // in, so a candidate under an absolute `path` is matched with that
        // prefix stripped. Without this, `glob: "src/*.js"` filtered
        // everything out whenever `path` was absolute.
        .match_cwd = cwd,
        .type_filter = type_filter,
        .before_lines = if (output_mode == .content) before else 0,
        .after_lines = if (output_mode == .content) after else 0,
        .output_mode = switch (output_mode) {
            .content => .content,
            .files_with_matches => .files_with_matches,
            .count => .count,
        },
        // `cwd` rather than the search root: git has to discover the repo,
        // and the root may be a single file or a subdirectory.
        .gitignore_cwd = cwd,
    });

    switch (result) {
        // A pattern the engine refuses is an ERROR, not a quiet "no matches".
        // See `rejectedPatternError`.
        .unsupported => |message| {
            defer allocator.free(message);
            return rejectedPatternError(allocator, pattern, message);
        },
        .rows => |rows| {
            defer allocator.free(rows);
            if (rows.len == 0) {
                return std.fmt.allocPrint(allocator, "no matches\n{s}", .{search_fallback.engine_note});
            }
            const paged = if (head_limit == 0 and offset == 0)
                try allocator.dupe(u8, rows)
            else
                try pageEntries(allocator, rows, offset, head_limit);
            defer allocator.free(paged);
            const totalled = try withCountTotal(allocator, paged, output_mode);
            defer allocator.free(totalled);
            return std.fmt.allocPrint(allocator, "{s}\n{s}", .{ totalled, search_fallback.engine_note });
        },
    }
}

/// The canonical error result for a pattern, glob or file type the search
/// engine rejects.
///
/// Documented behaviour: an input the search engine cannot compile comes back
/// as an error carrying the engine's own diagnostic, so the caller can correct
/// it and search again -- never as an empty result. zcode put the rejection in
/// the ordinary output slot instead, so a pattern like `interface{}`, which
/// the engine really cannot compile, read to the model as "there is no such
/// text here" and it moved on believing the symbol did not exist.
///
/// `tool_error.marker` is the machine-readable half, so a caller that renders
/// a tool result can flag it as an error rather than having to pattern-match
/// prose.
fn rejectedPatternError(allocator: std.mem.Allocator, pattern: []const u8, diagnostic: []const u8) ![]u8 {
    return std.fmt.allocPrint(
        allocator,
        "{s}\ngrep error: the search engine rejected the pattern '{s}'.\n{s}\n" ++
            "This is not an empty result -- the pattern never ran. Escape the metacharacters " ++
            "(for example '{{' and '}}') or rewrite the pattern, then search again.",
        .{ tool_error.marker, pattern, std.mem.trim(u8, diagnostic, " \t\r\n") },
    );
}

/// What a non-zero, non-1 exit from the search engine actually means.
pub const NonZeroExit = enum {
    /// Matches were printed; something along the walk could not be read.
    partial_walk,
    /// Nothing ran: the pattern, glob or file type would not compile.
    rejected_input,
    /// Nothing ran, for a reason that is not about the input.
    engine_failure,
};

/// Classify a non-zero exit. Matches on stdout settle it: ripgrep only
/// prints them when the pattern compiled and the walk started, so whatever
/// stderr says is about part of the tree, not about the input.
pub fn classifyNonZeroExit(stdout: []const u8, stderr: []const u8) NonZeroExit {
    if (stdout.len > 0) return .partial_walk;
    if (looksLikeRejectedInput(stderr)) return .rejected_input;
    return .engine_failure;
}

/// True when the engine's diagnostic is about an input it could not compile,
/// rather than something it met during the walk.
///
/// Deliberately a whitelist of compile diagnostics: anything unrecognised is
/// reported as a plain engine error, which says less but says nothing false.
/// Claiming "the pattern never ran" for a permission error would send the
/// model to rewrite a pattern that was correct.
fn looksLikeRejectedInput(diagnostic: []const u8) bool {
    const needles = [_][]const u8{
        "regex parse error",
        "error parsing regex",
        "error parsing glob",
        "unrecognized file type",
        "unrecognized flag",
        "pattern syntax error",
        "repetition quantifier",
        "unclosed",
        "unopened",
    };
    for (needles) |needle| {
        if (std.ascii.findIgnoreCase(diagnostic, needle) != null) return true;
    }
    return false;
}

/// A search that failed for a reason that is not about the input: no matches
/// were printed, so there is nothing to return, but the cause is named
/// verbatim instead of being guessed at.
fn searchEngineError(allocator: std.mem.Allocator, diagnostic: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, diagnostic, " \t\r\n");
    return std.fmt.allocPrint(
        allocator,
        "{s}\ngrep error: the search engine failed.\n{s}\n" ++
            "This is not an empty result -- the search did not complete. " ++
            "The pattern itself was accepted.",
        .{ tool_error.marker, if (trimmed.len > 0) trimmed else "(no diagnostic)" },
    );
}

/// A walk that hit something it could not read but still produced matches.
/// The matches are the answer and come first; the diagnostic rides along so
/// the caller knows the answer may be incomplete. NOT an error result: the
/// rows below it are real.
fn partialSearchResult(allocator: std.mem.Allocator, rows: []const u8, diagnostic: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, diagnostic, " \t\r\n");
    if (trimmed.len == 0) return allocator.dupe(u8, rows);
    return std.fmt.allocPrint(
        allocator,
        "{s}\n[search_incomplete=true] The search engine could not read part of the tree, so these matches may be incomplete:\n{s}",
        .{ rows, trimmed },
    );
}

/// Append the documented cross-file total to count-mode output.
///
/// Documented behaviour for `count` mode: a match count per file, followed by
/// a total across all matching files. zcode emitted only the per-file rows,
/// so the one number
/// the mode exists to produce -- how common the pattern is across the
/// codebase -- was left for the model to add up, which it is both bad at and
/// should not have to do. A non-count mode passes straight through.
///
/// The total is computed from the rows actually being returned, so it agrees
/// with what the caller can see even after `head_limit`/`offset` paginate.
fn withCountTotal(allocator: std.mem.Allocator, rows: []const u8, output_mode: OutputMode) ![]u8 {
    if (output_mode != .count) return allocator.dupe(u8, rows);

    var total: usize = 0;
    var files: usize = 0;
    var lines = std.mem.splitScalar(u8, rows, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        const colon = std.mem.lastIndexOfScalar(u8, trimmed, ':') orelse continue;
        const count = std.fmt.parseInt(usize, std.mem.trim(u8, trimmed[colon + 1 ..], " \t"), 10) catch continue;
        total += count;
        files += 1;
    }
    if (files == 0) return allocator.dupe(u8, rows);

    const sep: []const u8 = if (std.mem.endsWith(u8, rows, "\n")) "" else "\n";
    return std.fmt.allocPrint(
        allocator,
        "{s}{s}Total: {d} {s} across {d} {s}",
        .{
            rows,
            sep,
            total,
            if (total == 1) "match" else "matches",
            files,
            if (files == 1) "file" else "files",
        },
    );
}

/// bench-r14: the documented answer to an `offset` that points past the last
/// entry of a search that DID find something.
///
/// tools-reference, "Grep tool behavior": when the `offset` parameter points
/// past the last match for a pattern that has matches, Grep returns
/// `No entries at this offset`, so the model widens or resets the offset
/// instead of concluding the pattern does not match.
///
/// The distinction is the whole point. `paginateLines` answers an over-large
/// offset with an empty page, and an empty page reads exactly like the
/// empty-result text -- so the model learned that the needle is absent and
/// stopped looking, when in fact every match sat before its window.
const offset_past_end_notice = "No entries at this offset";

/// `paginateLines`, plus the notice above when `offset` ran past the last
/// entry of a result that HAD entries.
///
/// `text` is the engine's unpaginated output, so "had entries" is asked of the
/// search rather than of the page -- which is what separates "your window is
/// too far along" from "nothing matched". The notice replaces the page rather
/// than being appended to it: there is nothing on that page to show beside it,
/// and both callers' count-mode totaller leaves a row-less result alone.
fn pageEntries(allocator: std.mem.Allocator, text: []const u8, offset: usize, head_limit: usize) ![]u8 {
    const paged = try paginateLines(allocator, text, offset, head_limit);
    // Only an offset can empty a non-empty result: `head_limit == 0` means
    // unlimited, and any positive limit keeps at least the first line.
    if (paged.len > 0 or offset == 0) return paged;
    if (std.mem.trim(u8, text, " \t\r\n").len == 0) return paged;
    allocator.free(paged);
    return allocator.dupe(u8, offset_past_end_notice);
}

/// tools-20: skip `offset` lines, then keep at most `head_limit` of the
/// remaining ones (0 = unlimited). Operates on the raw newline-delimited
/// rg output regardless of output_mode -- each mode already emits one
/// logical entry per line (a path, a "path:count", or a "path:line:text"
/// match/context row).
fn paginateLines(allocator: std.mem.Allocator, text: []const u8, offset: usize, head_limit: usize) ![]u8 {
    var out = std.array_list.Managed(u8).init(allocator);
    errdefer out.deinit();

    var idx: usize = 0;
    var kept: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        // splitScalar yields a trailing empty segment when `text` ends with
        // '\n' -- drop it so pagination counts real lines, not that artifact.
        if (line.len == 0 and lines.peek() == null) break;
        if (idx < offset) {
            idx += 1;
            continue;
        }
        if (head_limit > 0 and kept >= head_limit) break;
        try out.appendSlice(line);
        try out.append('\n');
        idx += 1;
        kept += 1;
    }

    return out.toOwnedSlice();
}

test "tools-20: head_limit and offset paginate the combined output" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(rt.io, .{ .sub_path = "many.txt", .data = "match 1\nmatch 2\nmatch 3\nmatch 4\nmatch 5\n" });
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    // No pagination: all 5 lines (content mode, -n prefixes each).
    const all = try grep(testing.allocator, cwd, "match", "many.txt", 10, false, false, 0, "", "", .content, 0, 0, 0, 0);
    defer testing.allocator.free(all);
    if (std.mem.indexOf(u8, all, "unavailable") != null) return; // rg not installed

    var all_lines: usize = 0;
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, rowsOnly(all), "\n"), '\n');
    while (it.next()) |_| all_lines += 1;
    try testing.expectEqual(@as(usize, 5), all_lines);

    // head_limit=2: only the first 2 lines survive.
    const limited = try grep(testing.allocator, cwd, "match", "many.txt", 10, false, false, 0, "", "", .content, 0, 0, 2, 0);
    defer testing.allocator.free(limited);
    var limited_lines: usize = 0;
    var it2 = std.mem.splitScalar(u8, std.mem.trimEnd(u8, rowsOnly(limited), "\n"), '\n');
    while (it2.next()) |_| limited_lines += 1;
    try testing.expectEqual(@as(usize, 2), limited_lines);
    try testing.expect(std.mem.indexOf(u8, limited, "match 1") != null);
    try testing.expect(std.mem.indexOf(u8, limited, "match 5") == null);

    // offset=3, head_limit=0: skips the first 3, keeps the rest (2 lines).
    const skipped = try grep(testing.allocator, cwd, "match", "many.txt", 10, false, false, 0, "", "", .content, 0, 0, 0, 3);
    defer testing.allocator.free(skipped);
    try testing.expect(std.mem.indexOf(u8, skipped, "match 1") == null);
    try testing.expect(std.mem.indexOf(u8, skipped, "match 4") != null);
}

test "bench-r14: an offset past the last match says so instead of reporting no match" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(rt.io, .{ .sub_path = "one.txt", .data = "NEEDLE here\n" });
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    // The needle exists exactly once and the window starts at 50. Answering
    // that with the empty-result text teaches the model the string is absent.
    const past = try grep(testing.allocator, cwd, "NEEDLE", "one.txt", 10, false, false, 0, "", "", .content, 0, 0, 0, 50);
    defer testing.allocator.free(past);
    try testing.expect(std.mem.indexOf(u8, past, offset_past_end_notice) != null);
    try testing.expect(std.mem.indexOf(u8, past, "no matches") == null);

    // A pattern that really is absent keeps the empty-result text: the notice
    // must not become the answer to every fruitless search.
    const absent = try grep(testing.allocator, cwd, "HAYSTACK", "one.txt", 10, false, false, 0, "", "", .content, 0, 0, 0, 50);
    defer testing.allocator.free(absent);
    try testing.expect(std.mem.indexOf(u8, absent, offset_past_end_notice) == null);
    try testing.expect(std.mem.indexOf(u8, absent, "no matches") != null);

    // And an offset inside the result still pages normally.
    const inside = try grep(testing.allocator, cwd, "NEEDLE", "one.txt", 10, false, false, 0, "", "", .content, 0, 0, 0, 0);
    defer testing.allocator.free(inside);
    try testing.expect(std.mem.indexOf(u8, inside, offset_past_end_notice) == null);
    try testing.expect(std.mem.indexOf(u8, inside, "NEEDLE") != null);
}

test "bench-r14: pageEntries separates an over-large offset from an empty result" {
    // head_limit alone never empties a non-empty result, so it never raises
    // the notice -- the page it keeps is the first line.
    const limited = try pageEntries(testing.allocator, "a\nb\n", 0, 1);
    defer testing.allocator.free(limited);
    try testing.expectEqualStrings("a\n", limited);

    const past = try pageEntries(testing.allocator, "a\nb\n", 9, 0);
    defer testing.allocator.free(past);
    try testing.expectEqualStrings(offset_past_end_notice, past);

    // Nothing to be past: an empty engine result pages to empty, and the
    // caller's own "no matches" text is the right answer.
    const empty = try pageEntries(testing.allocator, "", 9, 0);
    defer testing.allocator.free(empty);
    try testing.expectEqualStrings("", empty);

    // The last entry is reachable; one past it is not.
    const last = try pageEntries(testing.allocator, "a\nb\n", 1, 0);
    defer testing.allocator.free(last);
    try testing.expectEqualStrings("b\n", last);
}

test "tools-20: -B/-A produce asymmetric context distinct from -C" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(rt.io, .{ .sub_path = "ctx.txt", .data = "line1\nline2\nMATCH\nline4\nline5\n" });
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    // -B=0,-A=2: no lines before, two lines after.
    const after_only = try grep(testing.allocator, cwd, "MATCH", "ctx.txt", 10, false, false, 0, "", "", .content, 0, 2, 0, 0);
    defer testing.allocator.free(after_only);
    if (std.mem.indexOf(u8, after_only, "unavailable") != null) return; // rg not installed
    try testing.expect(std.mem.indexOf(u8, after_only, "line1") == null);
    try testing.expect(std.mem.indexOf(u8, after_only, "line4") != null);
    try testing.expect(std.mem.indexOf(u8, after_only, "line5") != null);
}

test "grep: a pattern or path spelled like a ripgrep flag is searched for, never obeyed" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // Run as a preprocessor, this file leaves a marker behind.
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "a.txt", .data = "touch RAN #--pre=/bin/sh\n" });
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const hit = try grep(testing.allocator, cwd, "--pre=/bin/sh", ".", 10, false, false, 0, "", "", .content, 0, 0, 0, 0);
    defer testing.allocator.free(hit);
    try testing.expect(std.mem.indexOf(u8, hit, "touch RAN") != null);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(rt.io, "RAN", .{}));

    // The same for the path, which has to exist to get as far as ripgrep.
    try tmp.dir.createDirPath(rt.io, "--pre=/bin/sh");
    const as_path = try grep(testing.allocator, cwd, "touch", "--pre=/bin/sh", 10, false, false, 0, "", "", .content, 0, 0, 0, 0);
    defer testing.allocator.free(as_path);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(rt.io, "RAN", .{}));
}

test "grep: a glob or type filter spelled like a ripgrep flag is never obeyed" {
    // `--glob <value>` and `--type <value>` consume the next word whatever it
    // starts with, so a model-chosen `--pre=/bin/sh` there is a glob or a
    // type name, never a preprocessor.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "a.txt", .data = "touch RAN #needle\n" });
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const by_glob = try grep(testing.allocator, cwd, "needle", ".", 10, false, false, 0, "--pre=/bin/sh", "", .content, 0, 0, 0, 0);
    defer testing.allocator.free(by_glob);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(rt.io, "RAN", .{}));

    const by_type = grep(testing.allocator, cwd, "needle", ".", 10, false, false, 0, "", "--pre=/bin/sh", .content, 0, 0, 0, 0) catch null;
    defer if (by_type) |out| testing.allocator.free(out);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(rt.io, "RAN", .{}));
}
