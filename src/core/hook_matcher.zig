//! P3 (PRD #534) hook matcher. Claude Code hook matchers use permission-rule
//! syntax for tool events (`Bash(git *)`, bare `Read`, `*`) and a simple field
//! value for non-tool events (e.g. SessionStart source `startup`). Reuses the
//! rule engine's glob so there is one wildcard implementation.
//!
//! No allocation. The one place that touches the filesystem is `matchesIf`'s
//! file-tool branch, which resolves the call's path the same way the
//! permission engine does (symlinks included) so an `if` pattern is anchored
//! identically in both seams -- see `matchesIf`.

const std = @import("std");
const pr = @import("permission_rules.zig");
const mini_regex = @import("mini_regex.zig");

/// Match a tool-event matcher against a tool call. Empty or "*" matches all.
/// `Tool(pattern)` matches the tool name (exact or "*") and globs the pattern
/// against the serialized tool input; a bare `Tool` matches the name only.
///
/// A name-only matcher (no `(`) reproduces the reference's `matchesPattern`
/// (`utils/hooks.ts:1346-1381`): if it is `^[A-Za-z0-9_|]+$` it is an exact or
/// pipe-separated exact list compared to the tool name; otherwise it is treated
/// as a regex tested (unanchored) against the tool name. An invalid regex never
/// matches (and never panics), matching the reference's catch-and-ignore path.
pub fn matchesTool(matcher: []const u8, tool_name: []const u8, tool_input: []const u8) bool {
    const m = std.mem.trim(u8, matcher, " \t");
    if (m.len == 0 or std.mem.eql(u8, m, "*")) return true;
    if (std.mem.indexOfScalar(u8, m, '(')) |lp| {
        const tool = std.mem.trim(u8, m[0..lp], " \t");
        var pat = m[lp + 1 ..];
        if (std.mem.lastIndexOfScalar(u8, pat, ')')) |rp| pat = pat[0..rp];
        if (!(std.mem.eql(u8, tool, "*") or std.mem.eql(u8, tool, tool_name))) return false;
        // Unanchored: tool_input is the serialized JSON args, so an anchored
        // glob like `git *` would never match. PRD #534 review fix.
        return pr.globContains(std.mem.trim(u8, pat, " \t"), tool_input);
    }
    if (isExactOrList(m)) return matchesList(m, tool_name);
    // Anything else is a regex tested against the tool name (unanchored).
    return mini_regex.matches(m, tool_name);
}

/// Which characters separate the segments of an exact-list matcher. The
/// documented matcher table admits `|` and `,` for every event except
/// `FileChanged` and `StopFailure`, whose values are paths / free text and
/// which therefore list with `|` alone.
pub const ListSeparators = enum { pipe_and_comma, pipe_only };

/// True if `m` is an exact string or an exact list rather than a pattern:
/// only letters, digits, `_`, `-`, space and the admitted separators. This is
/// the documented discriminator -- "only letters, digits, `_`, `-`, spaces,
/// `,` and `|`" is an exact string or a list of exact strings, anything else
/// is a pattern. The `-`, space and `,` were missing before, so the
/// doc-advertised `Edit, Write` fell through to the regex branch and matched
/// nothing.
fn isExactOrList(m: []const u8) bool {
    if (m.len == 0) return false;
    for (m) |c| {
        const ok = (c >= 'A' and c <= 'Z') or
            (c >= 'a' and c <= 'z') or
            (c >= '0' and c <= '9') or
            c == '_' or c == '-' or c == '|' or c == ',' or c == ' ';
        if (!ok) return false;
    }
    return true;
}

/// Split `m` on `|` and `,`, trim each segment, and exact-compare it to
/// `value`. An empty segment (a trailing separator) never matches.
fn matchesList(m: []const u8, value: []const u8) bool {
    var pipes = std.mem.splitScalar(u8, m, '|');
    while (pipes.next()) |piped| {
        var commas = std.mem.splitScalar(u8, piped, ',');
        while (commas.next()) |seg| {
            const trimmed = std.mem.trim(u8, seg, " \t");
            if (trimmed.len == 0) continue;
            if (std.mem.eql(u8, trimmed, value)) return true;
        }
    }
    return false;
}

/// Match a non-tool-event matcher against a single field value (e.g. the
/// SessionStart `source`, the Notification `notification_type`). Empty or "*"
/// matches all; otherwise the matcher is split into `|`/`,`-separated
/// alternatives and each one is globbed against the value.
///
/// The list branch is what makes the documented `startup|resume`,
/// `Explore|Plan`, `manual|auto` and `skills|user_settings` matchers fire at
/// all: the glob below implements only `*` and `?`, so a pipe or comma in the
/// matcher was matched as a literal byte and the hook silently never ran.
/// zcode keeps the glob (not an unanchored regex) as the non-list fallback,
/// because its non-tool matchers are documented and tested as globs
/// (`user_*`), which a regex engine would read differently.
pub fn matchesField(matcher: []const u8, value: []const u8) bool {
    return matchesFieldWith(matcher, value, .pipe_and_comma);
}

/// `matchesField` for the two events whose value is a path or free text, so
/// only `|` separates list segments (`FileChanged`, `StopFailure`).
pub fn matchesFieldPipeOnly(matcher: []const u8, value: []const u8) bool {
    return matchesFieldWith(matcher, value, .pipe_only);
}

fn matchesFieldWith(matcher: []const u8, value: []const u8, seps: ListSeparators) bool {
    const m = std.mem.trim(u8, matcher, " \t");
    if (m.len == 0 or std.mem.eql(u8, m, "*")) return true;
    var pipes = std.mem.splitScalar(u8, m, '|');
    while (pipes.next()) |piped| {
        switch (seps) {
            .pipe_only => if (matchesFieldSegment(piped, value)) return true,
            .pipe_and_comma => {
                var commas = std.mem.splitScalar(u8, piped, ',');
                while (commas.next()) |seg| {
                    if (matchesFieldSegment(seg, value)) return true;
                }
            },
        }
    }
    return false;
}

/// True when `seg` is a glob PATTERN rather than a literal value, i.e. when
/// `matchesFieldSegment` would wildcard it instead of comparing it byte for
/// byte.
///
/// The metacharacter set is exactly the one `pr.globMatch` implements -- `*`
/// and `?`, and nothing else. A `[` is deliberately NOT a metacharacter here
/// because it is not one there either: `[abc].txt` is matched as those nine
/// literal bytes, so a caller that needs to know "is this segment a name or a
/// pattern" must get the same answer this engine would give.
///
/// The caller that needs that distinction is the `FileChanged` watch list:
/// the event's `matcher` "serves two roles", and only the filtering role can
/// make sense of a pattern -- "each segment is registered as a literal
/// filename in the working directory", and `*.zig` is not a filename.
pub fn isGlobPattern(seg: []const u8) bool {
    return std.mem.indexOfAny(u8, seg, "*?") != null;
}

/// One alternative of a field matcher: trimmed, `*` matches all, otherwise
/// globbed. An empty alternative (a trailing separator) never matches, so
/// `startup|` cannot silently become a match-all.
fn matchesFieldSegment(seg: []const u8, value: []const u8) bool {
    const s = std.mem.trim(u8, seg, " \t");
    if (s.len == 0) return false;
    if (std.mem.eql(u8, s, "*")) return true;
    return pr.globMatch(s, value);
}

/// Per-hook `if` permission-rule pre-filter (`schemas/hooks.ts:19-27`,
/// `utils/hooks.ts:1390/1822-1848`). The `if` parses as a permission rule
/// `Tool(content)`; it matches when the tool name equals the call's tool and
/// the content matches the call. An empty `if` is no filter (always matches).
/// A bare `Tool` (no parens) matches the name only. This is the same
/// `Tool(pattern)` shape as `matchesTool`'s parens branch. For non-tool events
/// the `if` cannot be evaluated, so callers should skip a hook with a
/// non-empty `if` rather than call this.
///
/// How the content is matched depends on the CONTENT, not only on the tool,
/// exactly as it does in the permission engine, because the `if` field's
/// documented grammar IS permission-rule syntax:
///
///   * A file tool's content that names a DIRECTORY is a path pattern,
///     anchored against `cwd` through `pr.filePathIfPatternCovers`: "a
///     `dir/**` pattern such as `"Edit(src/**)"` matches only the `src`
///     directory in the working directory and the files under it. To match a
///     directory named `src` at any depth, write `"Edit(**/src/**)"`." That
///     answer is authoritative in both directions, so `Edit(src/**)` does
///     NOT fall through to the blob and find `src/**` inside
///     `"file_path":"<cwd>/vendor/src/app.txt"` as a substring.
///   * Anything else -- `Bash(git *)`, a `WebFetch` domain, an MCP tool's
///     arguments, and a separator-free content on a file tool such as
///     `Edit(*API_KEY*)` or `Grep(TODO*)` -- is globbed UNANCHORED against
///     the serialized args blob, which is the only reading that can find
///     `git *` inside `{"command":"git status"}` or an API key inside a
///     replacement string. `pr.filePathIfPatternCovers` returns `null` for
///     those rather than a definitive `false` (a definitive `false` would
///     silently stop a blocking `PreToolUse` guard from firing), so the
///     fallback below is reached whether or not the call carries a path
///     argument.
///
/// `cwd` is the working directory a relative pattern is anchored at. An empty
/// one cannot anchor one, so a relative pattern is then only compared against
/// the path as the call wrote it -- same as elsewhere in the engine.
pub fn matchesIf(if_cond: []const u8, tool_name: []const u8, tool_input: []const u8, cwd: []const u8) bool {
    const c = std.mem.trim(u8, if_cond, " \t");
    if (c.len == 0) return true;
    if (std.mem.indexOfScalar(u8, c, '(')) |lp| {
        const tool = std.mem.trim(u8, c[0..lp], " \t");
        var pat = c[lp + 1 ..];
        if (std.mem.lastIndexOfScalar(u8, pat, ')')) |rp| pat = pat[0..rp];
        if (!(std.mem.eql(u8, tool, "*") or std.mem.eql(u8, tool, tool_name))) return false;
        const p = std.mem.trim(u8, pat, " \t");
        if (p.len == 0) return true;
        // `cwd` twice: once as the directory a `path`/`./path` pattern
        // resolves against, and once as the anchor a single leading slash
        // resolves against. An `if` condition carries no settings source
        // this seam can see, and the working directory is the documented
        // anchor for the project and local settings files hooks live in, and
        // for "CLI flags or session rules" (`pr.PatternAnchor`).
        if (pr.filePathIfPatternCovers(p, cwd, cwd, tool_name, tool_input, .blob)) |covered| return covered;
        return pr.globContains(p, tool_input);
    }
    // Bare `Tool` with no content matches the tool name only.
    return std.mem.eql(u8, c, "*") or std.mem.eql(u8, c, tool_name);
}

const testing = std.testing;

test "matchesTool: empty and star match all" {
    try testing.expect(matchesTool("", "Bash", "anything"));
    try testing.expect(matchesTool("*", "Read", "x"));
}

test "matchesTool: Tool(pattern) globs the input" {
    try testing.expect(matchesTool("Bash(git *)", "Bash", "git status"));
    try testing.expect(!matchesTool("Bash(git *)", "Bash", "npm i"));
    try testing.expect(!matchesTool("Bash(git *)", "Read", "git status"));
    // unanchored: matches inside the serialized JSON tool args
    try testing.expect(matchesTool("Bash(git *)", "Bash", "{\"command\":\"git status\"}"));
    try testing.expect(!matchesTool("Bash(git *)", "Bash", "{\"command\":\"npm i\"}"));
}

test "matchesTool: bare tool matches name only" {
    try testing.expect(matchesTool("Read", "Read", "any.zig"));
    try testing.expect(!matchesTool("Read", "Write", "any.zig"));
}

test "matchesTool: pipe-separated exact list" {
    try testing.expect(matchesTool("Edit|Write", "Write", "x"));
    try testing.expect(matchesTool("Edit|Write", "Edit", "x"));
    try testing.expect(!matchesTool("Edit|Write", "Read", "x"));
    // single exact name still works through the pipe-list path
    try testing.expect(matchesTool("Bash", "Bash", "x"));
    try testing.expect(!matchesTool("Bash", "BashOutput", "x"));
}

test "matchesTool: regex matchers" {
    try testing.expect(matchesTool("^Notebook.*", "NotebookEdit", "x"));
    try testing.expect(matchesTool("^Bash$", "Bash", "x"));
    try testing.expect(!matchesTool("^Bash$", "BashOutput", "x"));
    // unanchored test() semantics: a regex (has a metachar, so not a pipe-list)
    // matches anywhere in the tool name.
    try testing.expect(matchesTool("Edit.*", "MultiEdit", "x"));
    try testing.expect(matchesTool("Edit$", "MultiEdit", "x"));
    // an invalid regex never matches (no panic)
    try testing.expect(!matchesTool("^(", "Bash", "x"));
}

test "matchesField: exact, glob, and wildcard" {
    try testing.expect(matchesField("startup", "startup"));
    try testing.expect(!matchesField("startup", "resume"));
    try testing.expect(matchesField("user_*", "user_settings"));
    try testing.expect(matchesField("", "anything"));
}

test "matchesTool: comma-separated and hyphenated exact lists" {
    // The documented `Edit, Write` and `Edit,Write` forms used to fall through
    // to the regex branch and match nothing.
    try testing.expect(matchesTool("Edit, Write", "Edit", "x"));
    try testing.expect(matchesTool("Edit, Write", "Write", "x"));
    try testing.expect(!matchesTool("Edit, Write", "Read", "x"));
    try testing.expect(matchesTool("Edit,Write", "Write", "x"));
    try testing.expect(!matchesTool("Edit,Write", "Read", "x"));
    // Mixed separators, and segments carrying the `-` the old charset rejected.
    try testing.expect(matchesTool("Edit|Write, Read", "Read", "x"));
    try testing.expect(matchesTool("my-tool", "my-tool", "x"));
    try testing.expect(!matchesTool("my-tool", "other", "x"));
    // A trailing separator does not turn into an empty always-matching segment.
    try testing.expect(!matchesTool("Edit,", "", "x"));
}

test "matchesField: pipe- and comma-separated non-tool lists fire" {
    // SessionStart source, PreCompact trigger, SubagentStart agent type,
    // ConfigChange source: all of these are documented as pipe lists and all
    // of them matched nothing while the field path was a bare glob.
    try testing.expect(matchesField("startup|resume", "startup"));
    try testing.expect(matchesField("startup|resume", "resume"));
    try testing.expect(!matchesField("startup|resume", "clear"));
    try testing.expect(matchesField("manual|auto", "auto"));
    try testing.expect(matchesField("Explore|Plan", "Plan"));
    try testing.expect(matchesField("skills, user_settings", "user_settings"));
    try testing.expect(!matchesField("skills, user_settings", "project_settings"));
    // Glob behaviour on a pattern matcher is unchanged.
    try testing.expect(matchesField("user_*", "user_settings"));
    try testing.expect(!matchesField("user_*", "skills"));
}

test "matchesFieldPipeOnly: comma and space stay literal for paths" {
    try testing.expect(matchesFieldPipeOnly("a.txt|b.txt", "b.txt"));
    try testing.expect(!matchesFieldPipeOnly("a.txt|b.txt", "c.txt"));
    // A path containing a comma is one value, not a two-segment list.
    try testing.expect(matchesFieldPipeOnly("notes,draft", "notes,draft"));
    try testing.expect(!matchesFieldPipeOnly("notes,draft", "notes"));
    // Globs still work for paths.
    try testing.expect(matchesFieldPipeOnly("src/*.zig", "src/main.zig"));
}

test "isGlobPattern: exactly the metacharacters this engine implements" {
    try testing.expect(isGlobPattern("*"));
    try testing.expect(isGlobPattern("*.zig"));
    try testing.expect(isGlobPattern("src/**/*.ts"));
    try testing.expect(isGlobPattern("?.env"));

    try testing.expect(!isGlobPattern(".env"));
    try testing.expect(!isGlobPattern("src/config.ts"));
    try testing.expect(!isGlobPattern(""));
    // `[` is not a metacharacter for `matchesFieldSegment`, so it must not be
    // one here either -- a caller asking "name or pattern?" has to get the
    // answer this engine would act on.
    try testing.expect(!isGlobPattern("[abc].txt"));
    try testing.expect(matchesFieldPipeOnly("[abc].txt", "[abc].txt"));
    try testing.expect(!matchesFieldPipeOnly("[abc].txt", "a.txt"));
}

test "matchesIf: Tool(content) gates by tool name and input glob" {
    // matching tool + matching content
    try testing.expect(matchesIf("Bash(git *)", "Bash", "git status", "/repo"));
    // matching tool + non-matching content
    try testing.expect(!matchesIf("Bash(git *)", "Bash", "npm i", "/repo"));
    // wrong tool name never matches
    try testing.expect(!matchesIf("Bash(git *)", "Read", "git status", "/repo"));
    // empty `if` is no filter
    try testing.expect(matchesIf("", "Bash", "anything", "/repo"));
    // unanchored: matches inside the serialized JSON tool args
    try testing.expect(matchesIf("Bash(git *)", "Bash", "{\"command\":\"git status\"}", "/repo"));
}

test "matchesIf: bare tool and wildcard forms" {
    // bare `Tool` (no parens) matches the name only
    try testing.expect(matchesIf("Read", "Read", "any.zig", "/repo"));
    try testing.expect(!matchesIf("Read", "Write", "any.zig", "/repo"));
    // `*` tool wildcard with content gates on content alone
    try testing.expect(matchesIf("*(git *)", "Bash", "git status", "/repo"));
    try testing.expect(!matchesIf("*(git *)", "Read", "npm i", "/repo"));
    // empty content matches any input for that tool
    try testing.expect(matchesIf("Bash()", "Bash", "anything", "/repo"));
    try testing.expect(!matchesIf("Bash()", "Read", "anything", "/repo"));
}

test "matchesIf: a file tool's dir/** pattern is anchored at the working directory" {
    // Documented (hooks, common fields): "In an `if` condition for a file
    // tool, a `dir/**` pattern such as `\"Edit(src/**)\"` matches only the
    // `src` directory in the working directory and the files under it. To
    // match a directory named `src` at any depth, write `\"Edit(**/src/**)\"`."
    //
    // Globbing the pattern unanchored against the args blob found `src/**`
    // inside the nested path as a substring, so the second sentence described
    // a distinction that did not exist.
    const root_args = "{\"file_path\":\"/repo/src/app.txt\"}";
    const nested_args = "{\"file_path\":\"/repo/vendor/src/app.txt\"}";

    try testing.expect(matchesIf("Edit(src/**)", "Edit", root_args, "/repo"));
    try testing.expect(!matchesIf("Edit(src/**)", "Edit", nested_args, "/repo"));

    // The documented any-depth spelling reaches both.
    try testing.expect(matchesIf("Edit(**/src/**)", "Edit", root_args, "/repo"));
    try testing.expect(matchesIf("Edit(**/src/**)", "Edit", nested_args, "/repo"));

    // An absolute pattern still works, and a cwd-relative one written for a
    // different workspace does not reach in.
    try testing.expect(matchesIf("Edit(//repo/src/**)", "Edit", root_args, "/repo"));
    try testing.expect(!matchesIf("Edit(src/**)", "Edit", root_args, "/other"));
}

test "matchesIf: a non-path content on a file tool still falls back to the args blob" {
    // A file tool whose call names no path argument has nothing to anchor to,
    // so the blob glob is all there is -- and a `Bash`-shaped `if` must keep
    // matching the command text (`pretooluse-matcher-regex-anchored` and the
    // `if`-on-Bash scenarios depend on it).
    try testing.expect(matchesIf("Grep(TODO*)", "Grep", "{\"pattern\":\"TODO fix\"}", "/repo"));
    // Two different path arguments: no single path, so no anchoring claim.
    const ambiguous = "{\"path\":\"/etc/hosts\",\"file_path\":\"/repo/src/app.txt\"}";
    try testing.expect(matchesIf("Read(src/**)", "Read", ambiguous, "/repo"));
}

test "matchesIf: a separator-free content on a file tool keeps the args blob even with a path argument" {
    // The presence of a path argument is NOT what makes a content a path
    // pattern. A content with no path separator in it cannot be anchored at
    // the working directory -- `*API_KEY*` and `TODO*` name no directory --
    // so it keeps the unanchored blob glob, exactly as a permission rule's
    // non-path content does (`pathContentMatches` ends in `argsMatch`).
    //
    // Reading it as a path pattern instead judged it against the basename
    // alone and returned a definitive `false`, which for a blocking
    // `PreToolUse` guard is fail-OPEN: the hook silently stopped firing.

    // A content-shaped guard on an `Edit` that carries `file_path`.
    const edit_args = "{\"file_path\":\"/repo/src/app.ts\",\"new_string\":\"API_KEY=sk-1\"}";
    try testing.expect(matchesIf("Edit(*API_KEY*)", "Edit", edit_args, "/repo"));

    // A `Grep` whose call names a search root as well as a pattern.
    const grep_args = "{\"pattern\":\"TODO\",\"path\":\"src\"}";
    try testing.expect(matchesIf("Grep(TODO*)", "Grep", grep_args, "/repo"));

    // The basename reading still gets its hit, through the same fallback.
    try testing.expect(matchesIf("Edit(*.ts)", "Edit", edit_args, "/repo"));
    try testing.expect(!matchesIf("Edit(*.rs)", "Edit", "{\"file_path\":\"/repo/src/app.ts\"}", "/repo"));

    // And a content with a separator in it is still anchored: the fallback is
    // for non-path contents only, so `src/**` must not reach a nested `src`.
    const nested = "{\"file_path\":\"/repo/vendor/src/app.txt\"}";
    try testing.expect(!matchesIf("Edit(src/**)", "Edit", nested, "/repo"));
}
