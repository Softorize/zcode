//! In-process Grep/Glob engine, used when the host has no `rg` binary.
//!
//! Grep and Glob both shell out to ripgrep, and the only handling for a
//! missing binary was a sentence back to the model -- `grep unavailable:
//! ripgrep (rg) is not installed`. On a hardened or offline image where only
//! the zcode binary is installed, that cost the agent BOTH of its
//! code-discovery tools at once, and the obvious workaround (`Bash("grep
//! -rn ...")`) is routed back to the Grep tool by bash_security, so there
//! was no way out.
//!
//! This module is that way out: a bounded directory walker plus
//! `core/mini_regex` for content matching and `pathGlobMatch` below for path
//! matching. It is deliberately NOT a ripgrep clone -- it is the answer to
//! "search still has to work". Output is shaped exactly like the
//! ripgrep output the callers already post-process (`path:line:text`,
//! `path-line-text` for context rows, bare paths, `path:count`), so the
//! pagination and mtime-sorting above it need no special case.
//!
//! Two honesty rules, because a search tool that quietly answers the wrong
//! question is worse than one that is absent:
//!   * A pattern using syntax `mini_regex` does not implement is REFUSED with
//!     the offending construct named, not matched approximately.
//!   * Every result carries a one-line note saying the builtin engine ran.

const std = @import("std");
const rt = @import("zcode_runtime");
const mini_regex = @import("../core/mini_regex.zig");
const gitignore = @import("../core/gitignore.zig");

/// Note appended to every builtin-engine result so the caller can tell which
/// engine answered (and that installing ripgrep will do better).
pub const engine_note = "[search engine: zcode builtin (ripgrep not found on PATH); install ripgrep for full regex support and faster searches]";

/// Walk bounds. Generous for a real repository, finite for a pathological
/// tree (a symlink loop, /, a mounted dataset).
pub const Limits = struct {
    /// Files considered (not necessarily read).
    max_files: usize = 50_000,
    /// Directory nesting below the search root.
    max_depth: usize = 24,
    /// Per-file read cap; a bigger file is searched up to this prefix.
    max_file_bytes: usize = 2 * 1024 * 1024,
    /// Bytes read across the whole search. This is the bound that keeps a
    /// Grep rooted at `/` (or at a mounted dataset) from turning into
    /// gigabytes of IO -- `max_files` alone does not, because each of those
    /// files may be megabytes.
    max_total_bytes: u64 = 64 * 1024 * 1024,
    /// Total output bytes before the result is cut short.
    max_output_bytes: usize = 512 * 1024,
};

pub const OutputMode = enum { content, files_with_matches, count };

/// Directory names never descended into. These are build outputs and
/// dependency caches: searching them buries the answer and costs minutes.
const skipped_dirs = [_][]const u8{
    ".git",         ".hg",         ".svn",
    "node_modules", "zig-out",     ".zig-cache",
    "zig-cache",    ".venv",       "venv",
    "__pycache__",  ".mypy_cache", ".pytest_cache",
    "target",       "dist",        ".next",
    ".cache",       ".terraform",  "vendor",
};

fn isSkippedDir(name: []const u8) bool {
    for (skipped_dirs) |d| {
        if (std.mem.eql(u8, name, d)) return true;
    }
    return false;
}

/// Extensions for the `rg --type <name>` names worth supporting. An
/// unrecognised type is reported rather than ignored, because silently
/// searching everything would answer a different question than asked.
fn extensionsForType(name: []const u8) ?[]const []const u8 {
    const table = .{
        .{ "zig", &[_][]const u8{ ".zig", ".zon" } },
        .{ "py", &[_][]const u8{ ".py", ".pyi" } },
        .{ "python", &[_][]const u8{ ".py", ".pyi" } },
        .{ "js", &[_][]const u8{ ".js", ".mjs", ".cjs", ".jsx" } },
        .{ "ts", &[_][]const u8{ ".ts", ".tsx", ".mts", ".cts" } },
        .{ "rust", &[_][]const u8{".rs"} },
        .{ "go", &[_][]const u8{".go"} },
        .{ "c", &[_][]const u8{ ".c", ".h" } },
        .{ "cpp", &[_][]const u8{ ".cc", ".cpp", ".cxx", ".hh", ".hpp", ".hxx" } },
        .{ "java", &[_][]const u8{".java"} },
        .{ "json", &[_][]const u8{".json"} },
        .{ "md", &[_][]const u8{ ".md", ".markdown" } },
        .{ "markdown", &[_][]const u8{ ".md", ".markdown" } },
        .{ "sh", &[_][]const u8{ ".sh", ".bash", ".zsh" } },
        .{ "yaml", &[_][]const u8{ ".yaml", ".yml" } },
        .{ "toml", &[_][]const u8{".toml"} },
        .{ "html", &[_][]const u8{ ".html", ".htm" } },
        .{ "css", &[_][]const u8{ ".css", ".scss" } },
    };
    inline for (table) |row| {
        if (std.mem.eql(u8, name, row[0])) return row[1];
    }
    return null;
}

fn hasAnyExtension(path: []const u8, exts: []const []const u8) bool {
    for (exts) |ext| {
        if (std.mem.endsWith(u8, path, ext)) return true;
    }
    return false;
}

// --- Path globs ------------------------------------------------------------

/// Path segments a glob or a candidate path is split into before matching.
/// Past the cap the candidate simply does not match: 128 segments is five
/// times the walker's `max_depth` plus room for an absolute search root.
const max_glob_segments: usize = 128;

/// Match a path against a ripgrep `--glob` pattern.
///
/// Both search tools are documented against ripgrep's glob dialect, which is
/// SEGMENT-AWARE -- and that is the whole of this function:
///
///   * "`**/*.js` matches all `.js` files at any depth": `**` stands for ZERO
///     or more whole path segments, so a `top.js` in the search root matches
///     as well as a nested one.
///   * "`src/**/*.ts` matches all `.ts` files under `src/`": a pattern that
///     contains a `/` is ANCHORED at the search root, and `*` / `?` never
///     cross a `/`. So `src/*.ts` finds only the `.ts` files directly in
///     `src/`, and `rules/*.py` with `path: "pricing"` finds nothing, because
///     the path it is matched against reads `pricing/rules/...`.
///   * "`*.{json,yaml}` matches `.json` and `.yaml` files": a pattern with NO
///     `/` is matched against the BASENAME alone, so it finds those files at
///     any depth. (The docs gloss that bullet as "in the current directory";
///     rg is what the reference actually runs, and `rg --files -g '*.py'`
///     lists nested `.py` files too, so the basename rule is what parity
///     means here. The braces are expanded by `globMatchBraces` below.)
///
/// (tools-reference, "Glob tool behavior". Each rule was also checked against
/// rg 15.1 on a tree of `pricing/{top.py,rules/tier_gold.py,rules/notes.txt,
/// nested/deep/leaf.py}` plus `other/x.py`: `-g 'pricing/**/*.py'` returns the
/// three `.py` files including `pricing/top.py`, `-g 'pricing/*.py'` returns
/// only `pricing/top.py`, and `-g 'rules/*.py'` returns nothing.)
///
/// The candidate is first re-spelled relative to `cwd` -- see
/// `relativizeToMatchRoot`, which is the frame of reference rg's `-g` matcher
/// works in and the reason a directory-prefixed pattern used to find nothing
/// here.
///
/// A leading `./` on the PATTERN is not stripped, because rg does not strip it
/// either (`-g './pricing/**/*.py'` returns nothing). A host with ripgrep and
/// a host without have to answer one pattern the same way.
pub fn pathGlobMatch(pattern: []const u8, path: []const u8, cwd: []const u8) bool {
    return pathGlobMatchRelative(pattern, relativizeToMatchRoot(path, cwd));
}

/// `pathGlobMatch` on a path already re-spelled by `relativizeToMatchRoot`.
fn pathGlobMatchRelative(pattern: []const u8, text: []const u8) bool {
    if (std.mem.indexOfScalar(u8, pattern, '/') == null) {
        const base = if (std.mem.lastIndexOfScalar(u8, text, '/')) |i| text[i + 1 ..] else text;
        return segmentMatch(pattern, base);
    }
    return anchoredGlobMatch(pattern, text);
}

/// Spell a candidate path the way ripgrep's `--glob` matcher sees it.
///
/// A glob is matched against the candidate *relative to the directory the
/// search was invoked in*, not against the spelling the walker emits -- so the
/// candidate loses, in this order:
///
///   1. a leading `./`. The walker spells a result under the default search
///      root `./like/this`, exactly as `rg --files` does, and rg matches its
///      globs against the path without that prefix. This is why the literal
///      `p` of `pricing/**/*.py` used to be compared against the `.` of
///      `./pricing/rules/tier_gold.py` and the first byte already lost.
///   2. `cwd`, plus any `/` that strip leaves behind. The walker spells a
///      result under an ABSOLUTE search root absolutely, so without this every
///      candidate under an absolute `path` began with an empty segment and no
///      segment-anchored pattern could ever line up. Probed on rg 15.1 with a
///      tree `fix/{src/deep.js,pricing/top.py}`: from cwd `fix`,
///      `-g 'src/*.js' "$PWD/src"`, `-g 'pricing/*.py' "$PWD"` and
///      `-g '*/*.js' "$PWD"` each return their file, and from cwd `/` the same
///      three return nothing -- rg's answer is governed by the cwd prefix.
///
/// An empty `cwd` skips step 2, and so does a candidate `cwd` is not a prefix
/// of: a path outside cwd keeps the spelling the walk emitted, which is again
/// rg's own rule (`rg --files -g 'src/*.js' ../sibling` returns nothing,
/// because the candidate reads `../sibling/src/up.js`).
///
/// The `cwd` strip is a raw byte-prefix strip with no segment boundary
/// required, because that is literally what rg does -- verified: with cwd
/// `.../rgprobe/fi`, `rg --files -g 'x/src/*.js' .../rgprobe/fix` returns
/// `.../rgprobe/fix/src/deep.js`, the candidate having been reduced to
/// `x/src/deep.js`. Requiring a boundary here would make the two engines
/// disagree about that pattern.
fn relativizeToMatchRoot(path: []const u8, cwd: []const u8) []const u8 {
    var p = path;
    if (std.mem.startsWith(u8, p, "./")) p = p[2..];
    if (cwd.len > 0 and std.mem.startsWith(u8, p, cwd)) {
        p = p[cwd.len..];
        if (std.mem.startsWith(u8, p, "/")) p = p[1..];
    }
    return p;
}

/// A whole-segment `**`. `***` and longer are treated the same rather than
/// rejected, so a typo degrades to "any depth" instead of to "no matches".
fn isDoubleStarSegment(seg: []const u8) bool {
    if (seg.len < 2) return false;
    for (seg) |c| {
        if (c != '*') return false;
    }
    return true;
}

/// Split `s` on `/` into `buf`, or null if it has more segments than the cap.
fn splitSegments(buf: *[max_glob_segments][]const u8, s: []const u8) ?[][]const u8 {
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, s, '/');
    while (it.next()) |seg| {
        if (n == max_glob_segments) return null;
        buf[n] = seg;
        n += 1;
    }
    return buf[0..n];
}

/// Segment-wise wildcard match, anchored at both ends. Same two-pointer
/// backtracking as `segmentMatch` below, one level up: a `**` segment plays
/// the part `*` plays among bytes, and `segmentMatch` plays the part byte
/// equality plays.
fn anchoredGlobMatch(pattern: []const u8, text: []const u8) bool {
    var pat_buf: [max_glob_segments][]const u8 = undefined;
    var txt_buf: [max_glob_segments][]const u8 = undefined;
    const pats = splitSegments(&pat_buf, pattern) orelse return false;
    const texts = splitSegments(&txt_buf, text) orelse return false;

    var pi: usize = 0;
    var ti: usize = 0;
    var star_pi: ?usize = null;
    var star_ti: usize = 0;

    while (ti < texts.len) {
        // `**` first: `segmentMatch` would also accept it, but greedily and
        // for exactly one segment, which is not what `**` means.
        if (pi < pats.len and isDoubleStarSegment(pats[pi])) {
            pi += 1;
            star_pi = pi;
            star_ti = ti;
        } else if (pi < pats.len and segmentMatch(pats[pi], texts[ti])) {
            pi += 1;
            ti += 1;
        } else if (star_pi) |sp| {
            // Mismatch: let the last `**` swallow one more segment and retry.
            pi = sp;
            star_ti += 1;
            ti = star_ti;
        } else return false;
    }

    // Path exhausted: whatever pattern is left has to be `**` segments, which
    // match zero segments.
    while (pi < pats.len and isDoubleStarSegment(pats[pi])) pi += 1;
    return pi == pats.len;
}

/// Wildcard match within ONE path segment: `*` is any run of bytes, `?` is
/// exactly one. Neither can match a `/`, which is free here because a segment
/// never contains one.
fn segmentMatch(pattern: []const u8, text: []const u8) bool {
    var p: usize = 0;
    var t: usize = 0;
    var star_p: ?usize = null;
    var star_t: usize = 0;

    while (t < text.len) {
        if (p < pattern.len and (pattern[p] == '?' or pattern[p] == text[t])) {
            p += 1;
            t += 1;
        } else if (p < pattern.len and pattern[p] == '*') {
            while (p < pattern.len and pattern[p] == '*') p += 1;
            star_p = p;
            star_t = t;
        } else if (star_p) |sp| {
            p = sp;
            star_t += 1;
            t = star_t;
        } else return false;
    }

    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

// --- Brace alternation -----------------------------------------------------

/// Longest pattern a brace expansion is attempted on. Past it the pattern is
/// matched literally, because the expansion buffer lives on the stack.
const max_brace_pattern_bytes: usize = 512;
/// Nesting depth before expansion gives up. `{a,{b,c}}` is depth 2.
const max_brace_depth: usize = 8;

/// Match `path` against `pattern`, expanding `{a,b}` alternation first.
///
/// Documented Glob behaviour: `*.{json,yaml}` matches `.json` and `.yaml`
/// files. ripgrep's `-g` understands braces natively, so the rg path already
/// did; this is the half the builtin engine was missing, where `*.{json,yaml}`
/// was matched as the literal name and answered "no matches found" for a
/// directory that plainly held both.
///
/// A `{` with no matching `}` (or a group with no comma) is matched
/// literally -- so a pattern that merely contains a brace keeps its old
/// meaning.
///
/// `cwd` is the directory the search was invoked from, which is the frame of
/// reference every alternation is matched in: see `relativizeToMatchRoot`,
/// applied once here rather than per alternation.
pub fn globMatchBraces(pattern: []const u8, path: []const u8, cwd: []const u8) bool {
    return globMatchBracesDepth(pattern, relativizeToMatchRoot(path, cwd), 0);
}

fn globMatchBracesDepth(pattern: []const u8, path: []const u8, depth: usize) bool {
    if (depth >= max_brace_depth or pattern.len > max_brace_pattern_bytes) {
        return pathGlobMatchRelative(pattern, path);
    }
    const group = findBraceGroup(pattern) orelse return pathGlobMatchRelative(pattern, path);

    const prefix = pattern[0..group.open];
    const suffix = pattern[group.close + 1 ..];
    const body = pattern[group.open + 1 .. group.close];

    var buf: [max_brace_pattern_bytes]u8 = undefined;
    var alts = TopLevelCommas{ .body = body };
    while (alts.next()) |alt| {
        const total = prefix.len + alt.len + suffix.len;
        if (total > buf.len) return pathGlobMatchRelative(pattern, path);
        @memcpy(buf[0..prefix.len], prefix);
        @memcpy(buf[prefix.len..][0..alt.len], alt);
        @memcpy(buf[prefix.len + alt.len ..][0..suffix.len], suffix);
        if (globMatchBracesDepth(buf[0..total], path, depth + 1)) return true;
    }
    return false;
}

const BraceGroup = struct { open: usize, close: usize };

/// Locate the first brace group that actually alternates: a `{`, its matching
/// `}`, and at least one top-level comma between them. A backslash escapes
/// the next byte, so `\{` is a literal brace and never opens a group.
fn findBraceGroup(pattern: []const u8) ?BraceGroup {
    var i: usize = 0;
    while (i < pattern.len) : (i += 1) {
        if (pattern[i] == '\\') {
            i += 1;
            continue;
        }
        if (pattern[i] != '{') continue;

        var depth: usize = 0;
        var has_comma = false;
        var j: usize = i;
        while (j < pattern.len) : (j += 1) {
            if (pattern[j] == '\\') {
                j += 1;
                continue;
            }
            switch (pattern[j]) {
                '{' => depth += 1,
                '}' => {
                    depth -= 1;
                    if (depth == 0) {
                        if (has_comma) return .{ .open = i, .close = j };
                        break; // `{abc}` -- no alternation, keep looking.
                    }
                },
                ',' => if (depth == 1) {
                    has_comma = true;
                },
                else => {},
            }
        }
    }
    return null;
}

/// Split a brace body on its top-level commas, so `{a,{b,c}}` yields `a` and
/// `{b,c}` (the recursion expands the latter).
const TopLevelCommas = struct {
    body: []const u8,
    pos: usize = 0,
    done: bool = false,

    fn next(self: *TopLevelCommas) ?[]const u8 {
        if (self.done) return null;
        const start = self.pos;
        var depth: usize = 0;
        var i = start;
        while (i < self.body.len) : (i += 1) {
            if (self.body[i] == '\\') {
                i += 1;
                continue;
            }
            switch (self.body[i]) {
                '{' => depth += 1,
                '}' => if (depth > 0) {
                    depth -= 1;
                },
                ',' => if (depth == 0) {
                    self.pos = i + 1;
                    return self.body[start..i];
                },
                else => {},
            }
        }
        self.done = true;
        return self.body[start..];
    }
};

pub const PatternError = error{UnsupportedSyntax};

/// Rewrite the PCRE shorthand classes `mini_regex` does not know into classes
/// it does, and refuse anything else it would silently mis-read.
///
/// `mini_regex` treats `\x` as "literal x", so a pattern containing `\d`
/// would match the letter `d` -- a wrong answer presented as a right one.
/// Translating the common shorthands covers most real search patterns;
/// everything left over (lookaround, inline flags, backreferences, absolute
/// anchors, unicode classes) is reported to the caller, which then says
/// ripgrep is needed. `\b`/`\B`, `{n,m}` and `(?:...)` used to be on that
/// list and are engine features now (bench-r10 (c)) -- a malformed `{...}` is
/// still an error, because that is a pattern ripgrep itself rejects and Grep
/// is documented to report as one.
///
/// Caller owns the returned slice. `unsupported` is set to the construct that
/// forced the refusal.
pub fn translatePattern(
    allocator: std.mem.Allocator,
    pattern: []const u8,
    unsupported: *[]const u8,
) (PatternError || std.mem.Allocator.Error)![]u8 {
    var out = std.array_list.Managed(u8).init(allocator);
    errdefer out.deinit();
    unsupported.* = "";

    var i: usize = 0;
    // Whether we are inside a `[...]` bracket expression, and whether the
    // next byte is the first *member* of it. Both matter: a shorthand must
    // expand to a bare range with NO brackets when it is already inside a
    // class, and a `]` in the first member position is a literal `]` (which
    // is what mini_regex's parseClass does), not the end of the class.
    //
    // Before this tracking existed, `[\d]+` expanded to `[[0-9]]+`, which
    // mini_regex reads as "one char that is `[` or a digit, followed by one
    // or more literal `]`" -- it matches essentially nothing and the caller
    // reports `no matches`. `[\w-]` and `[\s]` were mistranslated the same
    // way. A wrong answer dressed as a right one is exactly what this
    // module refuses to produce, and on a host without ripgrep there is
    // nothing to cross-check it against.
    var in_class = false;
    var class_first = false;
    while (i < pattern.len) : (i += 1) {
        const c = pattern[i];
        if (c == '\\' and i + 1 < pattern.len) {
            const n = pattern[i + 1];
            if (in_class) {
                // Inside a class, a member is a bare char or `lo-hi` range,
                // so the shorthands contribute their ranges unbracketed.
                const bare: ?[]const u8 = switch (n) {
                    'd' => "0-9",
                    'w' => "A-Za-z0-9_",
                    's' => " \t\r\n",
                    't' => "\t",
                    'n' => "\n",
                    'r' => "\r",
                    else => null,
                };
                if (bare) |e| {
                    try out.appendSlice(e);
                    i += 1;
                    class_first = false;
                    continue;
                }
                // mini_regex's class items are (lo, hi) ranges with a single
                // negation flag for the whole class, so it cannot express
                // "this one member is everything EXCEPT a digit". Refusing
                // is the honest answer; silently dropping the negation would
                // match far too much.
                switch (n) {
                    'D', 'W', 'S' => {
                        unsupported.* = "negated shorthand inside a character class (\\D/\\W/\\S in [...])";
                        return error.UnsupportedSyntax;
                    },
                    // Inside a class, PCRE's `\b` is a BACKSPACE, not the
                    // word boundary it is outside one. `mini_regex`'s class
                    // parser would read it as a literal `b`, so it is
                    // refused here rather than answered wrongly -- the
                    // boundary assertion itself is supported, just not in
                    // this position, which the message says.
                    'b' => {
                        unsupported.* = "backspace escape inside a character class (\\b in [...]; outside a class \\b is supported)";
                        return error.UnsupportedSyntax;
                    },
                    else => {},
                }
            }
            if (!in_class) {
                const expansion: ?[]const u8 = switch (n) {
                    'd' => "[0-9]",
                    'D' => "[^0-9]",
                    'w' => "[A-Za-z0-9_]",
                    'W' => "[^A-Za-z0-9_]",
                    's' => "[ \t\r\n]",
                    'S' => "[^ \t\r\n]",
                    't' => "\t",
                    'n' => "\n",
                    'r' => "\r",
                    else => null,
                };
                if (expansion) |e| {
                    try out.appendSlice(e);
                    i += 1;
                    continue;
                }
            }
            switch (n) {
                // `\b` / `\B` are NOT here any more: `core/mini_regex` has
                // them as zero-width assertions, so they travel through
                // untranslated. Live round 9 lost a whole agent turn to
                // `Grep {pattern: "def rule_417\\b", -A: 3}` coming back as
                // "the builtin fallback engine does not support word boundary
                // (\b)" -- on a host with no ripgrep, an ordinary pattern.
                'A', 'z', 'Z', 'k', 'p', 'P', 'u', 'x' => {
                    unsupported.* = switch (n) {
                        'A', 'z', 'Z' => "absolute anchor (\\A/\\z)",
                        'k' => "backreference (\\k)",
                        'p', 'P' => "unicode class (\\p)",
                        else => "numeric escape (\\u/\\x)",
                    };
                    return error.UnsupportedSyntax;
                },
                else => {
                    // A plain escaped metacharacter -- mini_regex handles it.
                    try out.append(c);
                    try out.append(n);
                    i += 1;
                    class_first = false;
                    continue;
                },
            }
        }
        if (in_class) {
            switch (c) {
                ']' => {
                    if (!class_first) in_class = false;
                    class_first = false;
                },
                // `[^` keeps the first-member position (so `[^]]` is a class
                // of one literal `]`); a `^` anywhere else in a class is an
                // ordinary member and leaves the flag alone, since it is
                // already false by then.
                '^' => {},
                // `{`, `[`, `(` and friends are all literal members inside a
                // class, in PCRE and in mini_regex alike.
                else => class_first = false,
            }
            try out.append(c);
            continue;
        }
        switch (c) {
            '[' => {
                in_class = true;
                class_first = true;
                try out.append(c);
            },
            // `{` used to be refused outright ("counted repetition
            // ({n,m})"). `core/mini_regex` parses `{n}` / `{n,}` / `{n,m}`
            // now, so a real quantifier passes straight through.
            //
            // A brace that opens NO well-formed bound is still an error here,
            // and deliberately: "A pattern, glob, or file type that ripgrep
            // rejects returns an error that includes ripgrep's diagnostic, so
            // Claude can correct the input and search again" (tools-reference)
            // -- and an unescaped `interface{}` is that page's own example of
            // a rejected pattern. `mini_regex` itself is lenient (its other
            // caller is the hook matcher, where JavaScript `RegExp`
            // semantics make `{}` a literal), so the strictness belongs on
            // this side of the seam, where Grep's documented contract lives.
            '{' => {
                if (countedRepeatEnd(pattern, i) == null) {
                    unsupported.* = "an invalid repetition quantifier -- ripgrep rejects a `{...}` that is not `{n}`, `{n,}` or `{n,m}`. Escape the braces (`\\{\\}`) to search for them literally";
                    return error.UnsupportedSyntax;
                }
                try out.append(c);
            },
            '(' => {
                // `(?:` is a non-capturing group the engine accepts. Every
                // other `(?` form is a construct it cannot express, and
                // naming it is better than the engine's own
                // `error.InvalidPattern`, which surfaces as "no matches".
                if (i + 1 < pattern.len and pattern[i + 1] == '?' and
                    (i + 2 >= pattern.len or pattern[i + 2] != ':'))
                {
                    unsupported.* = if (i + 2 >= pattern.len)
                        "an unterminated group ((?)"
                    else switch (pattern[i + 2]) {
                        '=', '!', '<' => "lookaround or a named group ((?=...)/(?!...)/(?<...))",
                        else => "inline group flags ((?i) and friends)",
                    };
                    return error.UnsupportedSyntax;
                }
                try out.append(c);
            },
            else => try out.append(c),
        }
    }
    return out.toOwnedSlice();
}

/// Index of the `}` closing a well-formed counted repetition that starts at
/// `pattern[open]` (`{n}`, `{n,}` or `{n,m}`), or null when the brace opens no
/// quantifier at all -- which is what ripgrep rejects.
///
/// Must agree with `core/mini_regex`'s `parseCountedRepeat`: that one reads
/// the same three shapes and treats anything else as a literal brace, and
/// this one is what decides whether Grep ever lets such a pattern reach it.
fn countedRepeatEnd(pattern: []const u8, open: usize) ?usize {
    var i = open + 1;
    const digits_start = i;
    while (i < pattern.len and pattern[i] >= '0' and pattern[i] <= '9') i += 1;
    if (i == digits_start) return null; // `{}`, `{x}`, `{,2}`
    if (i < pattern.len and pattern[i] == ',') {
        i += 1;
        const max_start = i;
        while (i < pattern.len and pattern[i] >= '0' and pattern[i] <= '9') i += 1;
        // `{n,}` is legal; `{n,x}` is not.
        if (i == max_start and (i >= pattern.len or pattern[i] != '}')) return null;
    }
    if (i >= pattern.len or pattern[i] != '}') return null;
    return i;
}

/// Lowercase a copy of `text` for the case-insensitive comparison. Caller
/// owns the result.
fn lowerAlloc(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    const out = try allocator.alloc(u8, text.len);
    for (text, 0..) |c, i| out[i] = std.ascii.toLower(c);
    return out;
}

/// One file the walker found: `display` is the path as ripgrep would print
/// it, `abs` is where to open it.
const Found = struct {
    display: []u8,
    abs: []u8,
};

/// Collect every regular file under `root_abs`, in directory order.
///
/// `display_root` is prefixed onto each result so the emitted paths match
/// what `rg <display_root>` would print. Caller owns the list and each entry.
fn collectFiles(
    allocator: std.mem.Allocator,
    root_abs: []const u8,
    display_root: []const u8,
    limits: Limits,
) !std.array_list.Managed(Found) {
    var out = std.array_list.Managed(Found).init(allocator);
    errdefer {
        for (out.items) |f| {
            allocator.free(f.display);
            allocator.free(f.abs);
        }
        out.deinit();
    }

    // Queue of (absolute dir, display dir, depth). Breadth-first keeps the
    // shallow, usually more relevant, files first.
    const Pending = struct { abs: []u8, display: []u8, depth: usize };
    var queue = std.array_list.Managed(Pending).init(allocator);
    defer {
        for (queue.items) |p| {
            allocator.free(p.abs);
            allocator.free(p.display);
        }
        queue.deinit();
    }

    // A single file as the search root is legal for Grep (`rg pat file.txt`).
    if (std.Io.Dir.cwd().statFile(rt.io, root_abs, .{})) |st| {
        if (st.kind != .directory) {
            try out.append(.{
                .display = try allocator.dupe(u8, display_root),
                .abs = try allocator.dupe(u8, root_abs),
            });
            return out;
        }
    } else |_| {}

    try queue.append(.{
        .abs = try allocator.dupe(u8, root_abs),
        .display = try allocator.dupe(u8, display_root),
        .depth = 0,
    });

    var head: usize = 0;
    while (head < queue.items.len) : (head += 1) {
        const pending = queue.items[head];
        if (out.items.len >= limits.max_files) break;

        var dir = std.Io.Dir.cwd().openDir(rt.io, pending.abs, .{ .iterate = true }) catch continue;
        defer dir.close(rt.io);
        var it = dir.iterate();
        while (it.next(rt.io) catch null) |entry| {
            if (out.items.len >= limits.max_files) break;
            if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;

            const child_abs = try std.fs.path.join(allocator, &.{ pending.abs, entry.name });
            errdefer allocator.free(child_abs);
            const child_display = try joinDisplay(allocator, pending.display, entry.name);
            errdefer allocator.free(child_display);

            switch (entry.kind) {
                .directory => {
                    if (isSkippedDir(entry.name) or pending.depth + 1 > limits.max_depth) {
                        allocator.free(child_abs);
                        allocator.free(child_display);
                        continue;
                    }
                    try queue.append(.{ .abs = child_abs, .display = child_display, .depth = pending.depth + 1 });
                },
                .file => try out.append(.{ .display = child_display, .abs = child_abs }),
                else => {
                    // Symlinks are not followed: a link back up the tree
                    // would make the walk unbounded, and ripgrep does not
                    // follow them either without --follow.
                    allocator.free(child_abs);
                    allocator.free(child_display);
                },
            }
        }
    }

    return out;
}

/// Join a display directory and a child name the way ripgrep prints it: a
/// `.` root yields `./child`, anything else `root/child`.
fn joinDisplay(allocator: std.mem.Allocator, dir: []const u8, name: []const u8) ![]u8 {
    if (dir.len == 0) return allocator.dupe(u8, name);
    if (std.mem.endsWith(u8, dir, "/")) return std.fmt.allocPrint(allocator, "{s}{s}", .{ dir, name });
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir, name });
}

fn freeFound(allocator: std.mem.Allocator, list: *std.array_list.Managed(Found)) void {
    for (list.items) |f| {
        allocator.free(f.display);
        allocator.free(f.abs);
    }
    list.deinit();
}

/// Looks like a binary: a NUL byte in the sampled prefix. Matches ripgrep's
/// default of skipping binary files rather than dumping bytes at the model.
fn looksBinary(bytes: []const u8) bool {
    const sample = bytes[0..@min(bytes.len, 8 * 1024)];
    return std.mem.indexOfScalar(u8, sample, 0) != null;
}

/// Which of `found` git's ignore rules match, as a set of the entries' own
/// `abs` slices. The walker itself knows nothing about .gitignore, so every
/// ignore-respecting caller applies the skip here, against git's answer for
/// the whole candidate set at once (see `core/gitignore.ignoredPathSet`).
///
/// Fails open in every direction: a host without git, a directory that is not
/// a repo, or an unanswerable path filters nothing. Both search tools share
/// this so a `.gitignore` can never mean one thing to Grep and another to
/// Glob.
///
/// An explicitly-named search root is searched whatever the ignore rules say
/// about it -- which is ripgrep's rule, verified against it: `rg NEEDLE
/// ignored/` returns every match under `ignored/` even with `ignored/` in
/// .gitignore, and so does `cd ignored && rg NEEDLE .`. Ignore rules describe
/// what a walk should not WANDER into, not what the caller may ask about by
/// name. Without this, searching inside a gitignored directory answered "no
/// matches" for what was plainly there.
fn ignoredAmong(
    allocator: std.mem.Allocator,
    found: []const Found,
    root_abs: []const u8,
    gitignore_cwd: []const u8,
) !std.StringHashMap(void) {
    const none = std.StringHashMap(void).init(allocator);
    if (found.len == 0) return none;

    const candidates = try allocator.alloc([]const u8, found.len);
    defer allocator.free(candidates);
    for (found, 0..) |f, i| candidates[i] = f.abs;
    return ignoredAbsPaths(allocator, candidates, root_abs, gitignore_cwd);
}

/// `ignoredAmong` over a bare list of absolute paths, as a set of the caller's
/// own slices.
///
/// This is the single predicate every ignore-respecting caller goes through,
/// whichever engine produced the candidates: the builtin walker above, and
/// ripgrep's own `--files` output (see `tools/glob.zig`). ripgrep cannot be
/// asked this question through its flags, because a `--glob` whitelist takes
/// PRECEDENCE over ignore files -- `rg --files -g '*.txt' .` lists a
/// gitignored `generated.txt` even with the vcs-ignore flag gone -- so merely
/// dropping `--no-ignore-vcs` leaves the knob a no-op on a host that has rg.
/// Post-filtering rg's answer here is what keeps a host with rg and a host
/// without from disagreeing about one `.gitignore`.
pub fn ignoredAbsPaths(
    allocator: std.mem.Allocator,
    abs_paths: []const []const u8,
    root_abs: []const u8,
    gitignore_cwd: []const u8,
) !std.StringHashMap(void) {
    const none = std.StringHashMap(void).init(allocator);
    if (abs_paths.len == 0) return none;

    const probe_cwd = if (gitignore_cwd.len > 0) gitignore_cwd else root_abs;
    {
        var root_probe = gitignore.ignoredPathSet(allocator, probe_cwd, &.{root_abs});
        defer root_probe.deinit();
        if (root_probe.count() > 0) return none;
    }

    return gitignore.ignoredPathSet(allocator, probe_cwd, abs_paths);
}

pub const GlobRequest = struct {
    /// Absolute directory to walk.
    root_abs: []const u8,
    /// How the root should appear in the emitted paths.
    display_root: []const u8,
    /// Glob applied to each path (full path first, then basename).
    pattern: []const u8,
    max_results: usize,
    /// Directory the search was invoked from, i.e. the session cwd. ripgrep
    /// roots its `--glob` matcher there and re-spells every candidate relative
    /// to it before matching, so a pattern carrying a directory prefix lines
    /// up even when `root_abs` made the candidate absolute. Empty means "match
    /// the walker's own spelling", which is only right when `display_root` is
    /// already relative to cwd. See `relativizeToMatchRoot`.
    match_cwd: []const u8 = "",
    limits: Limits = .{},
    /// Skip files git ignores. Glob is documented NOT to by default ("By
    /// default, Glob returns all matching files including gitignored ones"),
    /// which is the one place it is meant to differ from Grep -- so unlike
    /// `GrepRequest` this defaults to false, and it is
    /// `CLAUDE_CODE_GLOB_NO_IGNORE=false` that turns it on.
    respect_gitignore: bool = false,
    /// Directory to run `git check-ignore` from. Defaults to `root_abs`; the
    /// caller passes the session cwd so the probe lands inside the repo even
    /// when the walk root is a subdirectory handed in by the model.
    gitignore_cwd: []const u8 = "",
};

/// Glob fallback: newline-separated paths, in the shape `rg --files -g` emits
/// so the caller's mtime sort and clipping still apply.
pub fn globFiles(allocator: std.mem.Allocator, req: GlobRequest) ![]u8 {
    var found = try collectFiles(allocator, req.root_abs, req.display_root, req.limits);
    defer freeFound(allocator, &found);

    var ignored = if (req.respect_gitignore)
        try ignoredAmong(allocator, found.items, req.root_abs, req.gitignore_cwd)
    else
        std.StringHashMap(void).init(allocator);
    defer ignored.deinit();

    var out = std.array_list.Managed(u8).init(allocator);
    errdefer out.deinit();
    var kept: usize = 0;
    for (found.items) |f| {
        if (req.pattern.len > 0 and !globMatchBraces(req.pattern, f.display, req.match_cwd)) continue;
        if (ignored.contains(f.abs)) continue;
        if (out.items.len + f.display.len + 1 > req.limits.max_output_bytes) break;
        try out.appendSlice(f.display);
        try out.append('\n');
        kept += 1;
        // The caller clips to max_results itself, but stopping early keeps a
        // huge tree from being materialized only to be thrown away.
        if (kept >= req.max_results * 8 and kept >= req.max_results) break;
    }
    return out.toOwnedSlice();
}

pub const GrepRequest = struct {
    root_abs: []const u8,
    display_root: []const u8,
    pattern: []const u8,
    /// Per-file match cap (ripgrep's `-m`).
    max_results: usize,
    case_insensitive: bool = false,
    /// Match across line boundaries (ripgrep's `-U`). The pattern is applied
    /// to the whole file instead of line by line, so a `\n` in the pattern
    /// can match one.
    multiline: bool = false,
    /// Path glob filter (ripgrep's `--glob`).
    glob: []const u8 = "",
    /// Directory the search was invoked from, i.e. the session cwd. Same role
    /// as `GlobRequest.match_cwd`: rg matches `--glob` against the candidate
    /// relative to it, so one `glob` argument cannot mean different things to
    /// a relative and an absolute `path`. See `relativizeToMatchRoot`.
    match_cwd: []const u8 = "",
    /// Language filter (ripgrep's `--type`).
    type_filter: []const u8 = "",
    before_lines: usize = 0,
    after_lines: usize = 0,
    output_mode: OutputMode = .content,
    /// Skip files git ignores, which is what ripgrep does by default and what
    /// Grep is documented to do -- hence the `true` default, which is where
    /// `GlobRequest`'s identically-named field differs from this one: Glob is
    /// documented NOT to, and only `CLAUDE_CODE_GLOB_NO_IGNORE=false` turns
    /// it on there. Both go through `ignoredAmong`.
    respect_gitignore: bool = true,
    /// Where to ask git about ignore rules. Empty means `root_abs`; the
    /// caller passes its cwd when the search root is a file or a
    /// subdirectory, so git discovers the repo from the right place.
    gitignore_cwd: []const u8 = "",
    limits: Limits = .{},
};

/// What a builtin grep produced: either ripgrep-shaped output or the reason
/// the builtin engine could not answer this question faithfully.
pub const GrepResult = union(enum) {
    /// Newline-delimited rows in ripgrep's shape. Empty means no matches.
    rows: []u8,
    /// The request needs real ripgrep. Message is caller-owned.
    unsupported: []u8,
};

/// Content search fallback.
pub fn grepContent(allocator: std.mem.Allocator, req: GrepRequest) !GrepResult {
    var unsupported_what: []const u8 = "";
    const translated = translatePattern(allocator, req.pattern, &unsupported_what) catch |err| switch (err) {
        error.UnsupportedSyntax => return .{ .unsupported = try std.fmt.allocPrint(
            allocator,
            "grep unavailable: ripgrep (rg) is not installed, and the builtin fallback engine does not support {s} in '{s}'. Install ripgrep, or rewrite the pattern without it.",
            .{ unsupported_what, req.pattern },
        ) },
        else => |e| return e,
    };
    defer allocator.free(translated);

    const type_exts: ?[]const []const u8 = blk: {
        if (req.type_filter.len == 0) break :blk null;
        if (extensionsForType(req.type_filter)) |exts| break :blk exts;
        return .{ .unsupported = try std.fmt.allocPrint(
            allocator,
            "grep unavailable: ripgrep (rg) is not installed, and the builtin fallback engine does not know the file type '{s}'. Install ripgrep, or pass a `glob` like '*.ext' instead.",
            .{req.type_filter},
        ) };
    };

    const needle_lower: ?[]u8 = if (req.case_insensitive) try lowerAlloc(allocator, translated) else null;
    defer if (needle_lower) |n| allocator.free(n);
    const effective_pattern: []const u8 = needle_lower orelse translated;

    var found = try collectFiles(allocator, req.root_abs, req.display_root, req.limits);
    defer freeFound(allocator, &found);

    // Grep respects .gitignore by default -- see `ignoredAmong`, which Glob
    // shares so one `.gitignore` means one thing to both tools.
    var ignored = if (req.respect_gitignore)
        try ignoredAmong(allocator, found.items, req.root_abs, req.gitignore_cwd)
    else
        std.StringHashMap(void).init(allocator);
    defer ignored.deinit();

    var out = std.array_list.Managed(u8).init(allocator);
    errdefer out.deinit();

    var total_read: u64 = 0;
    for (found.items) |f| {
        if (out.items.len >= req.limits.max_output_bytes) break;
        if (total_read >= req.limits.max_total_bytes) break;
        if (ignored.contains(f.abs)) continue;
        if (req.glob.len > 0 and !globMatchBraces(req.glob, f.display, req.match_cwd)) continue;
        if (type_exts) |exts| {
            if (!hasAnyExtension(f.display, exts)) continue;
        }

        const bytes = std.Io.Dir.cwd().readFileAlloc(rt.io, f.abs, allocator, .limited(req.limits.max_file_bytes)) catch |err| switch (err) {
            // Over the per-file cap: search the prefix rather than skip the
            // file silently.
            error.StreamTooLong => readPrefixAlloc(allocator, f.abs, req.limits.max_file_bytes) catch continue,
            else => continue,
        };
        defer allocator.free(bytes);
        total_read += bytes.len;
        if (looksBinary(bytes)) continue;

        try searchOneFile(allocator, &out, f.display, bytes, effective_pattern, req);
    }

    return .{ .rows = try out.toOwnedSlice() };
}

fn readPrefixAlloc(allocator: std.mem.Allocator, abs: []const u8, cap: usize) ![]u8 {
    const file = try std.Io.Dir.cwd().openFile(rt.io, abs, .{});
    defer file.close(rt.io);
    const buf = try allocator.alloc(u8, cap);
    errdefer allocator.free(buf);
    var got: usize = 0;
    var off: u64 = 0;
    while (got < cap) {
        const n = try file.readPositionalAll(rt.io, buf[got..], off);
        if (n == 0) break;
        got += n;
        off += n;
    }
    if (got == buf.len) return buf;
    const clipped = try allocator.alloc(u8, got);
    @memcpy(clipped, buf[0..got]);
    allocator.free(buf);
    return clipped;
}

/// Append one formatted row to `out`.
fn appendRow(
    allocator: std.mem.Allocator,
    out: *std.array_list.Managed(u8),
    comptime fmt: []const u8,
    args: anytype,
) !void {
    const row = try std.fmt.allocPrint(allocator, fmt, args);
    defer allocator.free(row);
    try out.appendSlice(row);
}

fn searchOneFile(
    allocator: std.mem.Allocator,
    out: *std.array_list.Managed(u8),
    display: []const u8,
    bytes: []const u8,
    pattern: []const u8,
    req: GrepRequest,
) !void {
    if (req.multiline) return searchOneFileMultiline(allocator, out, display, bytes, pattern, req);

    // Index the lines once so context rows can be emitted by number.
    var lines = std.array_list.Managed([]const u8).init(allocator);
    defer lines.deinit();
    var it = std.mem.splitScalar(u8, bytes, '\n');
    while (it.next()) |line| {
        // A trailing newline produces one empty final segment; drop it so
        // line numbers line up with what an editor shows.
        if (line.len == 0 and it.peek() == null) break;
        try lines.append(line);
    }

    // ripgrep's `-m` is only passed in content mode (it would change the
    // shape of -l/-c output), so the per-file cap applies there only --
    // otherwise a count would be silently clamped.
    const per_file_cap: usize = if (req.output_mode == .content)
        @max(@as(usize, 1), req.max_results)
    else
        std.math.maxInt(usize);
    var hits: usize = 0;
    // Highest line number already printed, so overlapping context windows do
    // not print the same row twice (ripgrep behaves the same way).
    var printed_through: usize = 0;

    for (lines.items, 0..) |line, idx| {
        if (hits >= per_file_cap) break;
        const lowered: ?[]u8 = if (req.case_insensitive) try lowerAlloc(allocator, line) else null;
        defer if (lowered) |l| allocator.free(l);
        const subject: []const u8 = lowered orelse line;

        if (!mini_regex.matches(pattern, subject)) continue;
        hits += 1;

        switch (req.output_mode) {
            .files_with_matches => {
                try out.appendSlice(display);
                try out.append('\n');
                return;
            },
            .count => {}, // tallied below
            .content => {
                const line_no = idx + 1;
                const before = @min(req.before_lines, idx);
                var ctx = line_no - before;
                while (ctx < line_no) : (ctx += 1) {
                    if (ctx <= printed_through) continue;
                    try appendRow(allocator, out, "{s}-{d}-{s}\n", .{ display, ctx, lines.items[ctx - 1] });
                    printed_through = ctx;
                }
                try appendRow(allocator, out, "{s}:{d}:{s}\n", .{ display, line_no, line });
                printed_through = line_no;

                var after = line_no + 1;
                const after_end = @min(lines.items.len, line_no + req.after_lines);
                while (after <= after_end) : (after += 1) {
                    if (after <= printed_through) continue;
                    try appendRow(allocator, out, "{s}-{d}-{s}\n", .{ display, after, lines.items[after - 1] });
                    printed_through = after;
                }
            },
        }
    }

    if (req.output_mode == .count and hits > 0) {
        try appendRow(allocator, out, "{s}:{d}\n", .{ display, hits });
    }
}

/// Multiline search (ripgrep's `-U`): the pattern is matched against the
/// whole file, not line by line, so a `\n` inside it can match one.
///
/// The line-by-line loop above cannot do this by construction -- it never
/// hands the engine a subject that contains a newline -- which is why
/// `multiline: true` silently found nothing in the builtin engine. Rows keep
/// ripgrep's `-U` shape: `path:<line of the match start>:<matched text>`,
/// matched text and all its newlines included.
fn searchOneFileMultiline(
    allocator: std.mem.Allocator,
    out: *std.array_list.Managed(u8),
    display: []const u8,
    bytes: []const u8,
    pattern: []const u8,
    req: GrepRequest,
) !void {
    const lowered: ?[]u8 = if (req.case_insensitive) try lowerAlloc(allocator, bytes) else null;
    defer if (lowered) |l| allocator.free(l);
    const subject: []const u8 = lowered orelse bytes;

    const per_file_cap: usize = if (req.output_mode == .content)
        @max(@as(usize, 1), req.max_results)
    else
        std.math.maxInt(usize);

    var hits: usize = 0;
    var pos: usize = 0;
    while (pos <= subject.len and hits < per_file_cap) {
        const span = mini_regex.find(pattern, subject[pos..]) orelse break;
        const start = pos + span.start;
        const end = pos + span.end;
        hits += 1;

        switch (req.output_mode) {
            .files_with_matches => {
                try out.appendSlice(display);
                try out.append('\n');
                return;
            },
            .count => {},
            .content => {
                // 1-based line number of the match's first byte.
                var line_no: usize = 1;
                for (bytes[0..start]) |c| {
                    if (c == '\n') line_no += 1;
                }
                try appendRow(allocator, out, "{s}:{d}:{s}\n", .{ display, line_no, bytes[start..end] });
            },
        }

        // A zero-width match would spin forever on the same offset.
        pos = if (end > start) end else start + 1;
    }

    if (req.output_mode == .count and hits > 0) {
        try appendRow(allocator, out, "{s}:{d}\n", .{ display, hits });
    }
}

// ===========================================================================
// Tests
// ===========================================================================

const testing = std.testing;
const builtin = @import("builtin");

test "translatePattern expands the shorthand classes mini_regex lacks" {
    var what: []const u8 = "";
    const d = try translatePattern(testing.allocator, "v\\d+", &what);
    defer testing.allocator.free(d);
    try testing.expectEqualStrings("v[0-9]+", d);

    const w = try translatePattern(testing.allocator, "\\w+\\s\\S", &what);
    defer testing.allocator.free(w);
    try testing.expectEqualStrings("[A-Za-z0-9_]+[ \t\r\n][^ \t\r\n]", w);

    // An escaped metacharacter is left for mini_regex to handle.
    const dot = try translatePattern(testing.allocator, "a\\.b", &what);
    defer testing.allocator.free(dot);
    try testing.expectEqualStrings("a\\.b", dot);
}

test "bench-r10: the documented everyday pattern syntax is answered, not refused" {
    // Live round 9, `edit-3000-line-file`: `Grep {pattern: "def rule_417\\b",
    // output_mode: "content", -A: 3}` came back as
    //   [tool_error=true] grep unavailable: ripgrep (rg) is not installed,
    //   and the builtin fallback engine does not support word boundary (\b)
    // -- a whole agent turn lost to an ordinary identifier search on a host
    // with no ripgrep. `\b`, `{n,m}` and `(?:...)` are now engine features
    // (see core/mini_regex), so they pass through and MATCH rather than being
    // refused or, worse, mis-read.
    var what: []const u8 = "";

    const b = try translatePattern(testing.allocator, "def rule_417\\b", &what);
    defer testing.allocator.free(b);
    try testing.expectEqualStrings("def rule_417\\b", b);
    try testing.expect(try mini_regex.matchesChecked(b, "def rule_417(x):"));
    // The whole point of the assertion: it must NOT match the longer name.
    try testing.expect(!try mini_regex.matchesChecked(b, "def rule_4171(x):"));

    const rep = try translatePattern(testing.allocator, "a{2,3}b", &what);
    defer testing.allocator.free(rep);
    try testing.expect(try mini_regex.matchesChecked(rep, "aab"));
    try testing.expect(!try mini_regex.matchesChecked(rep, "ab"));

    const group = try translatePattern(testing.allocator, "^(?:foo|bar)_id$", &what);
    defer testing.allocator.free(group);
    try testing.expect(try mini_regex.matchesChecked(group, "bar_id"));
    // Previously `(?:` parsed as the literal `?:`, so the first alternative
    // was the five characters `?:foo` -- this pattern matched the text
    // `?:foo_id` and NOT `foo_id`. Both halves flipped.
    try testing.expect(try mini_regex.matchesChecked(group, "foo_id"));
    try testing.expect(!try mini_regex.matchesChecked(group, "?:foo_id"));

    // ...and the escaped form of Go's `interface{}` searches for the braces.
    const iface = try translatePattern(testing.allocator, "interface\\{\\}", &what);
    defer testing.allocator.free(iface);
    try testing.expect(try mini_regex.matchesChecked(iface, "var x interface{}"));
}

test "bench-r10: a brace that opens no quantifier is still the documented error" {
    // "A pattern, glob, or file type that ripgrep rejects returns an error
    // that includes ripgrep's diagnostic, so Claude can correct the input and
    // search again" -- and the tools-reference page's own example of a
    // rejected pattern is an unescaped `interface{}`. Supporting `{n,m}` must
    // not quietly turn that documented error into a silent literal match;
    // bench scenario `grep-rejected-pattern-is-an-error` pins it.
    var what: []const u8 = "";
    for ([_][]const u8{ "interface{}", "a{x}", "a{,2}", "a{2", "a{2,x}" }) |bad| {
        try testing.expectError(
            error.UnsupportedSyntax,
            translatePattern(testing.allocator, bad, &what),
        );
        try testing.expect(std.mem.indexOf(u8, what, "repetition quantifier") != null);
    }

    // The well-formed shapes are not caught by the same check.
    for ([_][]const u8{ "a{2}", "a{2,}", "a{2,3}", "a{0,10}b" }) |good| {
        const out = try translatePattern(testing.allocator, good, &what);
        testing.allocator.free(out);
    }
}

test "countedRepeatEnd accepts only the three ripgrep shapes" {
    try testing.expectEqual(@as(?usize, 3), countedRepeatEnd("a{2}", 1));
    try testing.expectEqual(@as(?usize, 4), countedRepeatEnd("a{2,}", 1));
    try testing.expectEqual(@as(?usize, 5), countedRepeatEnd("a{2,3}", 1));
    try testing.expectEqual(@as(?usize, 6), countedRepeatEnd("a{12,3}x", 1));
    try testing.expectEqual(@as(?usize, null), countedRepeatEnd("a{}", 1));
    try testing.expectEqual(@as(?usize, null), countedRepeatEnd("a{x}", 1));
    try testing.expectEqual(@as(?usize, null), countedRepeatEnd("a{,2}", 1));
    try testing.expectEqual(@as(?usize, null), countedRepeatEnd("a{2", 1));
    try testing.expectEqual(@as(?usize, null), countedRepeatEnd("a{2,x}", 1));
    try testing.expectEqual(@as(?usize, null), countedRepeatEnd("a{", 1));
}

test "translatePattern refuses syntax it would otherwise mis-read" {
    // What is left is genuinely inexpressible, and saying so routes the
    // caller to ripgrep instead of answering a different question.
    var what: []const u8 = "";
    try testing.expectError(error.UnsupportedSyntax, translatePattern(testing.allocator, "(?=foo)bar", &what));
    try testing.expect(std.mem.indexOf(u8, what, "lookaround") != null);

    try testing.expectError(error.UnsupportedSyntax, translatePattern(testing.allocator, "(?i)foo", &what));
    try testing.expect(std.mem.indexOf(u8, what, "inline group flags") != null);

    try testing.expectError(error.UnsupportedSyntax, translatePattern(testing.allocator, "\\Afoo", &what));
    try testing.expect(std.mem.indexOf(u8, what, "absolute anchor") != null);

    // Inside a class PCRE's `\b` is a backspace, not the boundary assertion,
    // and the message says so rather than claiming `\b` is unsupported.
    try testing.expectError(error.UnsupportedSyntax, translatePattern(testing.allocator, "[\\b]", &what));
    try testing.expect(std.mem.indexOf(u8, what, "backspace") != null);
}

test "a shorthand inside a character class expands to a bare range" {
    // Regression (tools-07): the expansion loop had no in-class state, so
    // `[\d]+` became `[[0-9]]+` -- which mini_regex reads as "one char that
    // is `[` or a digit, followed by one or more literal `]`". It matched
    // nothing and the caller reported `no matches`. Using a shorthand inside
    // brackets is the most common way to write one.
    var what: []const u8 = "";

    const d = try translatePattern(testing.allocator, "[\\d]+", &what);
    defer testing.allocator.free(d);
    try testing.expectEqualStrings("[0-9]+", d);
    try testing.expect(try mini_regex.matchesChecked(d, "v42"));
    try testing.expect(!try mini_regex.matchesChecked(d, "none"));

    const w = try translatePattern(testing.allocator, "[\\w-]+", &what);
    defer testing.allocator.free(w);
    try testing.expectEqualStrings("[A-Za-z0-9_-]+", w);
    try testing.expect(try mini_regex.matchesChecked(w, "my-name_1"));
    try testing.expect(!try mini_regex.matchesChecked(w, "!!!"));

    const s = try translatePattern(testing.allocator, "a[\\s]b", &what);
    defer testing.allocator.free(s);
    try testing.expectEqualStrings("a[ \t\r\n]b", s);
    try testing.expect(try mini_regex.matchesChecked(s, "a\tb"));
    try testing.expect(!try mini_regex.matchesChecked(s, "axb"));

    // `{` and `[` are literal members inside a class, not metacharacters.
    const braces = try translatePattern(testing.allocator, "[{[]", &what);
    defer testing.allocator.free(braces);
    try testing.expectEqualStrings("[{[]", braces);

    // A `]` in the first member position is a literal, so the class does
    // not end there -- the tracking has to agree with mini_regex's parser.
    const lit = try translatePattern(testing.allocator, "[]\\d]x", &what);
    defer testing.allocator.free(lit);
    try testing.expectEqualStrings("[]0-9]x", lit);

    // Outside a class the bracketed expansion is still correct.
    const outside = try translatePattern(testing.allocator, "v\\d+", &what);
    defer testing.allocator.free(outside);
    try testing.expectEqualStrings("v[0-9]+", outside);
}

test "a negated shorthand inside a character class is refused, not mangled" {
    // mini_regex's class is a list of (lo, hi) ranges with one negation
    // flag for the whole class, so `[\s\S]` (the "any char including a
    // newline" idiom) cannot be expressed. Saying so routes the caller to
    // ripgrep; guessing would silently change what the pattern means.
    var what: []const u8 = "";
    try testing.expectError(error.UnsupportedSyntax, translatePattern(testing.allocator, "[\\s\\S]*", &what));
    try testing.expect(std.mem.indexOf(u8, what, "negated shorthand") != null);
    try testing.expectError(error.UnsupportedSyntax, translatePattern(testing.allocator, "[a\\D]", &what));
    try testing.expectError(error.UnsupportedSyntax, translatePattern(testing.allocator, "[\\W]", &what));

    // Outside a class they are expressible and still translated.
    const ok = try translatePattern(testing.allocator, "\\S\\W\\D", &what);
    defer testing.allocator.free(ok);
    try testing.expectEqualStrings("[^ \t\r\n][^A-Za-z0-9_][^0-9]", ok);
}

test "globFiles finds nested matches and skips build directories" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(rt.io, "src/core");
    try tmp.dir.createDirPath(rt.io, "node_modules/pkg");
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "src/main.zig", .data = "x" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "src/core/util.zig", .data = "x" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "src/readme.md", .data = "x" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "node_modules/pkg/index.zig", .data = "x" });

    const root = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);

    const out = try globFiles(testing.allocator, .{
        .root_abs = root,
        .display_root = ".",
        .pattern = "*.zig",
        .max_results = 100,
    });
    defer testing.allocator.free(out);

    try testing.expect(std.mem.indexOf(u8, out, "./src/main.zig") != null);
    try testing.expect(std.mem.indexOf(u8, out, "./src/core/util.zig") != null);
    try testing.expect(std.mem.indexOf(u8, out, "readme.md") == null);
    // node_modules is never descended into.
    try testing.expect(std.mem.indexOf(u8, out, "node_modules") == null);
}

test "grepContent emits ripgrep-shaped rows for each mode" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "a.txt", .data = "alpha\nneedle one\nbeta\nneedle two\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "b.txt", .data = "nothing here\n" });

    const root = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);

    const content = try grepContent(testing.allocator, .{
        .root_abs = root,
        .display_root = ".",
        .pattern = "needle",
        .max_results = 50,
    });
    defer testing.allocator.free(content.rows);
    try testing.expect(std.mem.indexOf(u8, content.rows, "./a.txt:2:needle one") != null);
    try testing.expect(std.mem.indexOf(u8, content.rows, "./a.txt:4:needle two") != null);
    try testing.expect(std.mem.indexOf(u8, content.rows, "b.txt") == null);

    const files = try grepContent(testing.allocator, .{
        .root_abs = root,
        .display_root = ".",
        .pattern = "needle",
        .max_results = 50,
        .output_mode = .files_with_matches,
    });
    defer testing.allocator.free(files.rows);
    try testing.expectEqualStrings("./a.txt\n", files.rows);

    const counts = try grepContent(testing.allocator, .{
        .root_abs = root,
        .display_root = ".",
        .pattern = "needle",
        .max_results = 50,
        .output_mode = .count,
    });
    defer testing.allocator.free(counts.rows);
    try testing.expectEqualStrings("./a.txt:2\n", counts.rows);
}

test "grepContent honours case_insensitive, glob and context lines" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "x.zig", .data = "one\nTARGET\nthree\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "y.md", .data = "target\n" });

    const root = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);

    const ci = try grepContent(testing.allocator, .{
        .root_abs = root,
        .display_root = ".",
        .pattern = "target",
        .max_results = 50,
        .case_insensitive = true,
    });
    defer testing.allocator.free(ci.rows);
    try testing.expect(std.mem.indexOf(u8, ci.rows, "x.zig:2:TARGET") != null);
    try testing.expect(std.mem.indexOf(u8, ci.rows, "y.md:1:target") != null);

    const globbed = try grepContent(testing.allocator, .{
        .root_abs = root,
        .display_root = ".",
        .pattern = "target",
        .max_results = 50,
        .case_insensitive = true,
        .glob = "*.zig",
    });
    defer testing.allocator.free(globbed.rows);
    try testing.expect(std.mem.indexOf(u8, globbed.rows, "x.zig") != null);
    try testing.expect(std.mem.indexOf(u8, globbed.rows, "y.md") == null);

    const ctx = try grepContent(testing.allocator, .{
        .root_abs = root,
        .display_root = ".",
        .pattern = "TARGET",
        .max_results = 50,
        .before_lines = 1,
        .after_lines = 1,
    });
    defer testing.allocator.free(ctx.rows);
    // Context rows use ripgrep's `-` separator, match rows use `:`.
    try testing.expect(std.mem.indexOf(u8, ctx.rows, "./x.zig-1-one") != null);
    try testing.expect(std.mem.indexOf(u8, ctx.rows, "./x.zig:2:TARGET") != null);
    try testing.expect(std.mem.indexOf(u8, ctx.rows, "./x.zig-3-three") != null);
}

test "bench-r10: a word-boundary search with context lines is answered by the builtin engine" {
    // The round-9 failure end to end: the pattern, the output mode and the
    // `-A 3` the agent actually sent, against the builtin engine. Every
    // documented Grep parameter in that call has to work with no ripgrep on
    // the host -- the pattern most of all, since a refusal costs a turn.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "rules.py",
        .data =
        \\def rule_4171(ctx):
        \\    return 1
        \\def rule_417(ctx):
        \\    a = 1
        \\    b = 2
        \\    return a + b
        ,
    });
    const root = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);

    const res = try grepContent(testing.allocator, .{
        .root_abs = root,
        .display_root = ".",
        .pattern = "def rule_417\\b",
        .max_results = 10,
        .output_mode = .content,
        .after_lines = 3,
        .respect_gitignore = false,
    });
    const rows = switch (res) {
        .rows => |r| r,
        .unsupported => |msg| {
            defer testing.allocator.free(msg);
            std.debug.print("builtin engine refused an ordinary pattern: {s}\n", .{msg});
            return error.TestUnexpectedResult;
        },
    };
    defer testing.allocator.free(rows);

    // The boundary did its job: line 3, not the `rule_4171` on line 1.
    try testing.expect(std.mem.indexOf(u8, rows, ":3:def rule_417(ctx):") != null);
    try testing.expect(std.mem.indexOf(u8, rows, "def rule_4171") == null);
    // ...and the three `-A` context rows came with it, in ripgrep's shape.
    try testing.expect(std.mem.indexOf(u8, rows, "-4-    a = 1") != null);
    try testing.expect(std.mem.indexOf(u8, rows, "-5-    b = 2") != null);
    try testing.expect(std.mem.indexOf(u8, rows, "-6-    return a + b") != null);
}

test "grepContent refuses an unsupported pattern rather than answering wrongly" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "a.txt", .data = "word\n" });
    const root = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);

    const res = try grepContent(testing.allocator, .{
        .root_abs = root,
        .display_root = ".",
        .pattern = "(?<=a)word",
        .max_results = 10,
    });
    defer testing.allocator.free(res.unsupported);
    try testing.expect(std.mem.indexOf(u8, res.unsupported, "lookaround") != null);
    try testing.expect(std.mem.indexOf(u8, res.unsupported, "Install ripgrep") != null);
}

test "pathGlobMatch anchors a directory-prefixed pattern at the search root" {
    // The regression. The walker spells a result under the default root
    // `./pricing/rules/tier_gold.py`, the way `rg --files` does, and rg
    // matches `-g` against the path with that `./` gone. Comparing the
    // pattern's literal `p` against the candidate's `.` made every relative
    // pattern carrying a static directory prefix answer "no matches found".
    try testing.expect(pathGlobMatch("pricing/**/*.py", "./pricing/rules/tier_gold.py", ""));
    try testing.expect(pathGlobMatch("pricing/**/*.py", "pricing/rules/tier_gold.py", ""));
    // Documented: "src/**/*.ts matches all .ts files under src/".
    try testing.expect(pathGlobMatch("src/**/*.ts", "./src/a.ts", ""));
    try testing.expect(pathGlobMatch("src/**/*.ts", "./src/deep/nested/a.ts", ""));
    try testing.expect(!pathGlobMatch("src/**/*.ts", "./other/a.ts", ""));
    try testing.expect(!pathGlobMatch("src/**/*.ts", "./src/a.tsx", ""));

    // Anchored means anchored: the prefix is matched from the search root, not
    // found anywhere in the path.
    try testing.expect(!pathGlobMatch("rules/*.py", "./pricing/rules/tier_gold.py", ""));
}

test "pathGlobMatch gives * and ** ripgrep's segment semantics" {
    // `**` is zero OR more segments: both verified against rg 15.1, where
    // `-g 'pricing/**/*.py'` lists `pricing/top.py` alongside the nested ones.
    try testing.expect(pathGlobMatch("pricing/**/*.py", "./pricing/top.py", ""));
    try testing.expect(pathGlobMatch("pricing/**/*.py", "./pricing/nested/deep/leaf.py", ""));
    // Documented: "**/*.js matches all .js files at any depth" -- depth 0 too.
    try testing.expect(pathGlobMatch("**/*.js", "./top.js", ""));
    try testing.expect(pathGlobMatch("**/*.js", "./src/deep/nested/leaf.js", ""));
    try testing.expect(!pathGlobMatch("**/*.js", "./src/leaf.ts", ""));

    // A single `*` does NOT cross a separator: `rg -g 'pricing/*.py'` returns
    // only `pricing/top.py` on the same tree.
    try testing.expect(pathGlobMatch("pricing/*.py", "./pricing/top.py", ""));
    try testing.expect(!pathGlobMatch("pricing/*.py", "./pricing/rules/tier_gold.py", ""));

    // `?` is one byte, and also does not cross a separator.
    try testing.expect(pathGlobMatch("src/foo?.zig", "./src/foo1.zig", ""));
    try testing.expect(!pathGlobMatch("src/foo?.zig", "./src/foo/.zig", ""));

    // A trailing `/**` takes everything below the prefix, at any depth.
    try testing.expect(pathGlobMatch("pricing/**", "./pricing/top.py", ""));
    try testing.expect(pathGlobMatch("pricing/**", "./pricing/rules/notes.txt", ""));
    try testing.expect(!pathGlobMatch("pricing/**", "./other/x.py", ""));

    // A pattern with no separator at all is matched against the basename, so
    // it still finds nested files -- globset's own rule, and the one the
    // pattern-free `*.{json,yaml}` bullet relies on.
    try testing.expect(pathGlobMatch("*.py", "./pricing/rules/tier_gold.py", ""));
    try testing.expect(pathGlobMatch("*.py", "top.py", ""));
    try testing.expect(!pathGlobMatch("*.py", "./pricing/rules/notes.txt", ""));

    // An absolute candidate with no cwd prefix to strip: the leading empty
    // segment is just another segment for `**`, and the basename rule does not
    // care. See the test below for the half that the cwd governs.
    try testing.expect(pathGlobMatch("**/*.py", "/abs/pricing/rules/tier_gold.py", ""));
    try testing.expect(pathGlobMatch("*.py", "/abs/pricing/rules/tier_gold.py", ""));
}

test "pathGlobMatch relativizes an absolute candidate to the invocation cwd" {
    // ripgrep matches `-g` against the candidate relative to the directory it
    // was invoked in, so an absolute candidate loses the cwd prefix BEFORE the
    // pattern is applied. Without that strip, a segment-anchored pattern could
    // never line up with an absolute candidate -- `src` was compared against
    // the empty leading segment of `/.../fix/src/deep.js` -- so every Glob or
    // Grep call that passed an absolute `path` plus a directory-prefixed
    // pattern answered "no matches found" while rg answered the file.
    //
    // Probed on rg 15.1, tree `fix/{src/deep.js,pricing/top.py,other/x.py}`,
    // from cwd `fix`:
    //   rg --files -g 'src/*.js'     "$PWD/src" -> $PWD/src/deep.js
    //   rg --files -g 'pricing/*.py' "$PWD"     -> $PWD/pricing/top.py
    //   rg --files -g '*/*.js'       "$PWD"     -> $PWD/src/deep.js
    const cwd = "/abs/fix";
    try testing.expect(pathGlobMatch("src/*.js", "/abs/fix/src/deep.js", cwd));
    try testing.expect(pathGlobMatch("pricing/*.py", "/abs/fix/pricing/top.py", cwd));
    // `*/*.js` is the shape that used to work only because the old byte-wise
    // matcher let `*` cross a `/`. It has to keep working, segment-wise.
    try testing.expect(pathGlobMatch("*/*.js", "/abs/fix/src/deep.js", cwd));
    try testing.expect(!pathGlobMatch("*/*.js", "/abs/fix/deep.js", cwd));
    try testing.expect(!pathGlobMatch("*/*.js", "/abs/fix/src/deep/leaf.js", cwd));

    // The same three invocations from cwd `/` return nothing on rg, because
    // the candidate is then spelled `abs/fix/src/deep.js` -- rg's answer is
    // governed by the cwd prefix, and so is this matcher's.
    try testing.expect(!pathGlobMatch("src/*.js", "/abs/fix/src/deep.js", "/"));
    try testing.expect(!pathGlobMatch("pricing/*.py", "/abs/fix/pricing/top.py", "/"));
    try testing.expect(!pathGlobMatch("*/*.js", "/abs/fix/src/deep.js", "/"));
    // `**`-led and basename patterns survive either spelling, which is why
    // they were the two shapes that masked this.
    try testing.expect(pathGlobMatch("**/*.py", "/abs/fix/pricing/top.py", "/"));
    try testing.expect(pathGlobMatch("*.py", "/abs/fix/pricing/top.py", "/"));

    // A candidate cwd is not a prefix of keeps the spelling the walk emitted,
    // which is rg's rule too: `rg --files -g 'src/*.js' ../sibling` returns
    // nothing, because the candidate reads `../sibling/src/up.js`.
    try testing.expect(!pathGlobMatch("src/*.js", "../sibling/src/up.js", cwd));
    try testing.expect(!pathGlobMatch("src/*.js", "/abs/sibling/src/up.js", cwd));
    try testing.expect(pathGlobMatch("*.js", "/abs/sibling/src/up.js", cwd));

    // A relative candidate under the default root is unaffected: cwd is
    // absolute, so it is never a prefix of one.
    try testing.expect(pathGlobMatch("pricing/*.py", "./pricing/top.py", cwd));
    try testing.expect(!pathGlobMatch("rules/*.py", "./pricing/rules/x.py", cwd));

    // A relative search root keeps rg's "prefix and all" rule: `rg --files
    // -g 'rules/*.py' pricing` returns nothing, because the candidate it
    // matches is `pricing/rules/tier_gold.py`.
    try testing.expect(!pathGlobMatch("rules/*.py", "pricing/rules/tier_gold.py", cwd));
    try testing.expect(pathGlobMatch("pricing/rules/*.py", "pricing/rules/tier_gold.py", cwd));

    // Brace alternation is matched in the same frame of reference, once.
    try testing.expect(globMatchBraces("src/*.{js,ts}", "/abs/fix/src/deep.js", cwd));
    try testing.expect(!globMatchBraces("src/*.{js,ts}", "/abs/fix/src/deep.py", cwd));
}

test "globMatchBraces expands alternation the way ripgrep's -g does" {
    // Documented Glob behaviour: `*.{json,yaml}` matches both extensions.
    // ripgrep understands braces natively; the builtin engine matched the
    // literal name and answered "no matches found".
    try testing.expect(globMatchBraces("*.{json,yaml}", "./config.json", ""));
    try testing.expect(globMatchBraces("*.{json,yaml}", "./config.yaml", ""));
    try testing.expect(!globMatchBraces("*.{json,yaml}", "./config.toml", ""));

    // More than one group, and nesting.
    try testing.expect(globMatchBraces("src/{core,tools}/*.{zig,zon}", "src/tools/grep.zig", ""));
    try testing.expect(!globMatchBraces("src/{core,tools}/*.{zig,zon}", "src/cli/repl.zig", ""));
    try testing.expect(globMatchBraces("*.{ts,{tsx,mts}}", "app.mts", ""));

    // A brace group with no comma, and an escaped brace, keep their old
    // literal meaning -- a pattern that merely contains a brace is not
    // silently reinterpreted.
    try testing.expect(globMatchBraces("a{b}c", "a{b}c", ""));
    try testing.expect(globMatchBraces("lit\\{x,y\\}", "lit\\{x,y\\}", "") or
        !globMatchBraces("lit\\{x,y\\}", "litx", ""));
}

test "globFiles matches both alternatives of a brace pattern" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "config.json", .data = "{}\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "config.yaml", .data = "key: value\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "config.toml", .data = "key = 'value'\n" });

    const root = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);

    const out = try globFiles(testing.allocator, .{
        .root_abs = root,
        .display_root = ".",
        .pattern = "*.{json,yaml}",
        .max_results = 100,
    });
    defer testing.allocator.free(out);

    try testing.expect(std.mem.indexOf(u8, out, "config.json") != null);
    try testing.expect(std.mem.indexOf(u8, out, "config.yaml") != null);
    try testing.expect(std.mem.indexOf(u8, out, "config.toml") == null);
}

test "grepContent matches across a line break when multiline is set" {
    // Documented behaviour: patterns match within a single line by default,
    // and `multiline: true` lets them match across line boundaries. The
    // line-by-line loop could not do this by construction -- it never hands
    // the engine a subject containing a newline -- so `multiline: true`
    // silently found nothing.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "block.txt", .data = "head OPENMARK\nCLOSEMARK tail\n" });
    // The same two words on one line, in the wrong order: only a real
    // cross-line match can tell these two files apart.
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "singleline.txt", .data = "CLOSEMARK then OPENMARK on one line\n" });

    const root = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);

    const hit = try grepContent(testing.allocator, .{
        .root_abs = root,
        .display_root = ".",
        .pattern = "OPENMARK\nCLOSEMARK",
        .max_results = 10,
        .multiline = true,
        .output_mode = .files_with_matches,
    });
    defer testing.allocator.free(hit.rows);
    try testing.expect(std.mem.indexOf(u8, hit.rows, "block.txt") != null);
    try testing.expect(std.mem.indexOf(u8, hit.rows, "singleline.txt") == null);

    // Content mode reports the line the match STARTS on, ripgrep's -U shape.
    const content = try grepContent(testing.allocator, .{
        .root_abs = root,
        .display_root = ".",
        .pattern = "OPENMARK\nCLOSEMARK",
        .max_results = 10,
        .multiline = true,
    });
    defer testing.allocator.free(content.rows);
    try testing.expect(std.mem.indexOf(u8, content.rows, "./block.txt:1:") != null);

    // Without multiline the same pattern must NOT match: that is the
    // default the flag exists to override.
    const single = try grepContent(testing.allocator, .{
        .root_abs = root,
        .display_root = ".",
        .pattern = "OPENMARK\nCLOSEMARK",
        .max_results = 10,
        .output_mode = .files_with_matches,
    });
    defer testing.allocator.free(single.rows);
    try testing.expectEqualStrings("", single.rows);
}

test "grepContent skips a gitignored file but Glob does not" {
    // Documented behaviour: Grep skips gitignored files, while Glob is
    // documented NOT to. This is the one place the two tools are meant to
    // differ, and the builtin engine had them behaving identically.
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);

    // A real repo, because the filter asks git rather than reimplementing
    // its pattern semantics. Without git this degrades to "nothing is
    // filtered", so the test says so rather than failing on a bare host.
    const init_result = std.process.run(testing.allocator, rt.io, .{
        .argv = &.{ "git", "init", "-q", "." },
        .cwd = .{ .path = root },
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
    }) catch return error.SkipZigTest;
    testing.allocator.free(init_result.stdout);
    testing.allocator.free(init_result.stderr);
    if (!(init_result.term == .exited and init_result.term.exited == 0)) return error.SkipZigTest;

    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".gitignore", .data = "ignored/\n" });
    try tmp.dir.createDirPath(rt.io, "ignored");
    try tmp.dir.createDirPath(rt.io, "tracked");
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "tracked/kept.txt", .data = "a NEEDLE here\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "ignored/hidden.txt", .data = "a NEEDLE here too\n" });

    const grepped = try grepContent(testing.allocator, .{
        .root_abs = root,
        .display_root = ".",
        .pattern = "NEEDLE",
        .max_results = 10,
        .output_mode = .files_with_matches,
        .gitignore_cwd = root,
    });
    defer testing.allocator.free(grepped.rows);
    try testing.expect(std.mem.indexOf(u8, grepped.rows, "tracked/kept.txt") != null);
    try testing.expect(std.mem.indexOf(u8, grepped.rows, "hidden.txt") == null);

    // Glob's half of the asymmetry: the gitignored file is still listed.
    const globbed = try globFiles(testing.allocator, .{
        .root_abs = root,
        .display_root = ".",
        .pattern = "*.txt",
        .max_results = 100,
    });
    defer testing.allocator.free(globbed);
    try testing.expect(std.mem.indexOf(u8, globbed, "tracked/kept.txt") != null);
    try testing.expect(std.mem.indexOf(u8, globbed, "ignored/hidden.txt") != null);

    // ... and the knob that closes the asymmetry
    // (`CLAUDE_CODE_GLOB_NO_IGNORE=false`, resolved in `tools/glob.zig`).
    // Glob then filters through the same `ignoredAmong` Grep used above, so
    // the two tools cannot read one .gitignore two ways.
    const filtered = try globFiles(testing.allocator, .{
        .root_abs = root,
        .display_root = ".",
        .pattern = "*.txt",
        .max_results = 100,
        .respect_gitignore = true,
        .gitignore_cwd = root,
    });
    defer testing.allocator.free(filtered);
    try testing.expect(std.mem.indexOf(u8, filtered, "tracked/kept.txt") != null);
    try testing.expect(std.mem.indexOf(u8, filtered, "ignored/hidden.txt") == null);
}

test "an explicitly named gitignored root is searched anyway" {
    // ripgrep's rule, verified against it: `rg NEEDLE ignored/` returns
    // every match under `ignored/` even with `ignored/` in .gitignore.
    // Ignore rules say what a walk should not wander into, not what the
    // caller may ask about by name -- otherwise grepping inside a
    // gitignored directory answers "no matches" for text that is there.
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);

    const init_result = std.process.run(testing.allocator, rt.io, .{
        .argv = &.{ "git", "init", "-q", "." },
        .cwd = .{ .path = root },
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
    }) catch return error.SkipZigTest;
    testing.allocator.free(init_result.stdout);
    testing.allocator.free(init_result.stderr);
    if (!(init_result.term == .exited and init_result.term.exited == 0)) return error.SkipZigTest;

    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".gitignore", .data = "build/\n" });
    try tmp.dir.createDirPath(rt.io, "build");
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "build/out.txt", .data = "a NEEDLE in the output\n" });

    const build_abs = try std.fs.path.join(testing.allocator, &.{ root, "build" });
    defer testing.allocator.free(build_abs);

    const res = try grepContent(testing.allocator, .{
        .root_abs = build_abs,
        .display_root = "build",
        .pattern = "NEEDLE",
        .max_results = 10,
        .output_mode = .files_with_matches,
        .gitignore_cwd = root,
    });
    defer testing.allocator.free(res.rows);
    try testing.expect(std.mem.indexOf(u8, res.rows, "out.txt") != null);
}

test "grepContent skips binary files" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "bin.dat", .data = "needle\x00\x01\x02" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "ok.txt", .data = "needle\n" });
    const root = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);

    const res = try grepContent(testing.allocator, .{
        .root_abs = root,
        .display_root = ".",
        .pattern = "needle",
        .max_results = 10,
    });
    defer testing.allocator.free(res.rows);
    try testing.expect(std.mem.indexOf(u8, res.rows, "ok.txt") != null);
    try testing.expect(std.mem.indexOf(u8, res.rows, "bin.dat") == null);
}
