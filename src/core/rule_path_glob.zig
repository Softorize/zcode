//! The glob dialect a `.claude/rules/*.md` file's `paths:` frontmatter is
//! written in.
//!
//! This is its own module rather than a widening of
//! `skill_visibility.globMatch` because the two dialects disagree on the one
//! character that matters most: in that matcher `*` crosses `/`, which skill
//! visibility and `claudeMdExcludes` both rely on, while a rule path's `*`
//! must stop at a separator -- `src/components/*.tsx` is documented to match
//! `.tsx` files "directly in the base directory's `src/components/`, not in
//! subfolders". A single matcher cannot have it both ways.
//!
//! What the documented table (memory#path-specific-rules) asks for, and what
//! this module implements:
//!
//!   | pattern                  | matches                                        |
//!   | ------------------------ | ---------------------------------------------- |
//!   | `**/*.ts`                | `.ts` files anywhere under the base directory  |
//!   | `src/**/*`               | all files under the base directory's `src/`    |
//!   | `*.md`                   | `.md` files anywhere under the base directory  |
//!   | `/*.md`                  | `.md` files directly in the base directory     |
//!   | `src/components/*.tsx`   | `.tsx` directly in `src/components/`           |
//!
//! So four rules, all of which fall out of the two entry points below:
//!
//!   * `*` and `?` and a bracket expression match WITHIN one path segment.
//!   * `**` is a whole segment and matches any run of segments, zero included
//!     (`src/**/*.ts` has to cover `src/app.ts`, which is how every example in
//!     the docs is written).
//!   * a pattern with no separator at all is matched against the file's NAME
//!     at any depth, which is what makes `*.md` mean "anywhere"; a leading `/`
//!     anchors the pattern at the base directory instead, which is what makes
//!     `/*.md` mean "not in subfolders".
//!   * `[` opens a bracket expression. "A pattern with a `[` that can't be
//!     read as a bracket expression, such as `photos [2024/**`, is invalid: it
//!     matches nothing, and the rule's other patterns keep working" -- so an
//!     unreadable one makes THAT pattern match nothing rather than raising,
//!     and `\[` (written `'photos \[2024/**'` inside YAML single quotes, which
//!     pass the backslash through) matches the literal bracket.
//!
//! Brace expansion is the other half: `expandBraces` turns `src/**/*.{ts,tsx}`
//! into two patterns before any of them is matched, under the documented
//! shared budget.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// "a rule's whole `paths` list shares one budget of 1,000 expanded patterns
/// and 4 MiB, and patterns without braces don't count against it".
pub const MAX_EXPANDED_PATTERNS: usize = 1000;
pub const MAX_EXPANDED_BYTES: usize = 4 * 1024 * 1024;

/// How many `matchPath` frames one `matches` call may spend. A pattern with
/// several `**` segments branches per segment boundary, so the bound is what
/// keeps a pathological `paths` entry from turning a tool call into a search.
/// Exhausting it reports "no match", never a hang.
const MATCH_STEP_BUDGET: usize = 10_000;

/// The expansion budget one rule's whole `paths` list shares. Create one per
/// rule file and hand the same one to every `expandBraces` call for it.
pub const ExpansionBudget = struct {
    patterns_left: usize = MAX_EXPANDED_PATTERNS,
    bytes_left: usize = MAX_EXPANDED_BYTES,
};

/// True when `pattern` means "every file", so it contributes no gating at all
/// and the rule it is written on loads unconditionally.
pub fn isMatchAll(pattern: []const u8) bool {
    return std.mem.eql(u8, pattern, "**") or std.mem.eql(u8, pattern, "/**");
}

/// Does `pattern` match `target`? `target` is a path relative to the rule's
/// base directory, with `/` separators and no leading slash (`""` is the base
/// directory itself).
///
/// An invalid pattern matches nothing -- that is the documented behaviour for
/// an unreadable bracket expression, and it is reported here rather than
/// through an error so one bad entry in a `paths` list cannot take the rule's
/// other patterns down with it.
pub fn matches(pattern: []const u8, target: []const u8) bool {
    if (pattern.len == 0) return false;
    if (!isValid(pattern)) return false;

    var pat = pattern;
    var anchored = false;
    if (pat[0] == '/') {
        pat = pat[1..];
        anchored = true;
        if (pat.len == 0) return false;
    }

    // A pattern that names a plain path (no wildcard) also covers everything
    // under it, so `paths: ["src/api"]` scopes the rule to `src/api/x.ts` the
    // same way `src/api/**` does.
    if (literalCovers(pat, target)) return true;

    var budget: usize = MATCH_STEP_BUDGET;
    if (matchPath(pat, target, &budget)) return true;

    // No separator anywhere: the pattern is about the file's name, at any
    // depth under the base directory. A leading `/` is exactly the opt-out.
    if (!anchored and firstUnescapedSlash(pat) == null) {
        const base = std.fs.path.basename(target);
        if (base.len != target.len) {
            budget = MATCH_STEP_BUDGET;
            return matchSegment(pat, base, &budget);
        }
    }
    return false;
}

/// Expand every brace group in `pattern` and append each result to `out` as an
/// `allocator`-owned string.
///
/// `budget` is charged only for brace-derived patterns, per the documented
/// "patterns without braces don't count against it". A pattern whose expansion
/// would overrun the budget is appended UNEXPANDED, so its literal braces
/// match no files -- also documented, and the reason this never fails a rule
/// load over a hostile pattern.
pub fn expandBraces(
    allocator: Allocator,
    pattern: []const u8,
    budget: *ExpansionBudget,
    out: *std.array_list.Managed([]const u8),
) !void {
    if (findGroup(pattern) == null) {
        try out.append(try allocator.dupe(u8, pattern));
        return;
    }

    var pending: std.array_list.Managed([]u8) = .init(allocator);
    var done: std.array_list.Managed([]u8) = .init(allocator);
    defer {
        for (pending.items) |p| allocator.free(p);
        pending.deinit();
        for (done.items) |p| allocator.free(p);
        done.deinit();
    }

    try pending.append(try allocator.dupe(u8, pattern));
    var bytes: usize = 0;
    var exceeded = false;

    while (pending.pop()) |item| {
        const group = findGroup(item) orelse {
            bytes += item.len;
            if (done.items.len + pending.items.len + 1 > budget.patterns_left or
                bytes > budget.bytes_left)
            {
                allocator.free(item);
                exceeded = true;
                break;
            }
            done.append(item) catch |err| {
                allocator.free(item);
                return err;
            };
            continue;
        };

        const prefix = item[0..group.start];
        const inside = item[group.start + 1 .. group.end];
        const suffix = item[group.end + 1 ..];
        var it = AlternativeIterator{ .text = inside };
        while (it.next()) |alt| {
            const grown = std.mem.concat(allocator, u8, &.{ prefix, alt, suffix }) catch |err| {
                allocator.free(item);
                return err;
            };
            pending.append(grown) catch |err| {
                allocator.free(grown);
                allocator.free(item);
                return err;
            };
        }
        allocator.free(item);
        if (pending.items.len + done.items.len > budget.patterns_left) {
            exceeded = true;
            break;
        }
    }

    if (exceeded) {
        try out.append(try allocator.dupe(u8, pattern));
        return;
    }

    try out.ensureUnusedCapacity(done.items.len);
    for (done.items) |p| out.appendAssumeCapacity(p);
    budget.patterns_left -= done.items.len;
    budget.bytes_left -= bytes;
    done.clearRetainingCapacity();
}

/// True when every `[` in `pattern` opens a bracket expression that closes on
/// the same path segment. The one documented way a rule-paths pattern can be
/// malformed.
pub fn isValid(pattern: []const u8) bool {
    var i: usize = 0;
    while (i < pattern.len) {
        switch (pattern[i]) {
            '\\' => i += 2,
            '[' => {
                var j = i + 1;
                // `[!...]`/`[^...]` negate, and a `]` written first is a
                // member rather than the terminator.
                if (j < pattern.len and (pattern[j] == '!' or pattern[j] == '^')) j += 1;
                if (j < pattern.len and pattern[j] == ']') j += 1;
                var closed = false;
                while (j < pattern.len) {
                    if (pattern[j] == '\\') {
                        j += 2;
                        continue;
                    }
                    // A bracket expression cannot span a separator, so a `/`
                    // first means this `[` never closes: `photos [2024/**`.
                    if (pattern[j] == '/') break;
                    if (pattern[j] == ']') {
                        closed = true;
                        break;
                    }
                    j += 1;
                }
                if (!closed) return false;
                i = j + 1;
            },
            else => i += 1,
        }
    }
    return true;
}

// ===========================================================================
// Matching
// ===========================================================================

/// Segment-wise match. `pat` and `text` are both positioned at a segment
/// boundary; `budget` bounds the `**` branching.
fn matchPath(pat: []const u8, text: []const u8, budget: *usize) bool {
    if (budget.* == 0) return false;
    budget.* -= 1;

    if (pat.len == 0) return text.len == 0;

    const pseg_end = firstUnescapedSlash(pat) orelse pat.len;
    const pseg = pat[0..pseg_end];
    const pat_has_more = pseg_end < pat.len;
    const prest = if (pat_has_more) pat[pseg_end + 1 ..] else "";

    if (std.mem.eql(u8, pseg, "**")) {
        // A trailing `**` is "everything from here down", and the zero-segment
        // reading of that is the directory itself: `src/**` covers `src`.
        if (!pat_has_more) return true;
        // Zero directories first -- `src/**/*.ts` has to match `src/app.ts`.
        if (matchPath(prest, text, budget)) return true;
        var i: usize = 0;
        while (i < text.len) : (i += 1) {
            if (text[i] != '/') continue;
            if (matchPath(prest, text[i + 1 ..], budget)) return true;
        }
        return false;
    }

    const tseg_end = std.mem.indexOfScalar(u8, text, '/') orelse text.len;
    const text_has_more = tseg_end < text.len;
    if (!matchSegment(pseg, text[0..tseg_end], budget)) return false;

    if (!pat_has_more) return !text_has_more;
    // The pattern continues past a text that does not: only a `**` tail can
    // still match (`src/**` against `src`).
    if (!text_has_more) return matchPath(prest, "", budget);
    return matchPath(prest, text[tseg_end + 1 ..], budget);
}

/// Wildcard match inside ONE path segment: `*` (any run, never crossing `/`
/// because the caller already split on it), `?`, `[...]`, `\` escapes,
/// everything else literal. Two-pointer with backtracking on the last `*`.
fn matchSegment(pat: []const u8, text: []const u8, budget: *usize) bool {
    var pi: usize = 0;
    var ti: usize = 0;
    var star_pi: ?usize = null;
    var star_ti: usize = 0;

    while (true) {
        if (budget.* == 0) return false;
        budget.* -= 1;

        if (pi < pat.len) {
            switch (pat[pi]) {
                '*' => {
                    // Collapse a run of `*`; a `**` that is not a whole
                    // segment (`src/a**b/x`) is just "any run" here.
                    while (pi < pat.len and pat[pi] == '*') pi += 1;
                    star_pi = pi;
                    star_ti = ti;
                    continue;
                },
                '?' => if (ti < text.len) {
                    pi += 1;
                    ti += 1;
                    continue;
                },
                '[' => if (ti < text.len) {
                    if (matchClass(pat, pi, text[ti])) |next_pi| {
                        pi = next_pi;
                        ti += 1;
                        continue;
                    }
                },
                '\\' => if (pi + 1 < pat.len and ti < text.len and pat[pi + 1] == text[ti]) {
                    pi += 2;
                    ti += 1;
                    continue;
                },
                else => if (ti < text.len and pat[pi] == text[ti]) {
                    pi += 1;
                    ti += 1;
                    continue;
                },
            }
        } else if (ti == text.len) {
            return true;
        }

        // Mismatch: give the most recent `*` one more character.
        if (star_pi) |sp| {
            if (star_ti < text.len) {
                star_ti += 1;
                ti = star_ti;
                pi = sp;
                continue;
            }
        }
        return false;
    }
}

/// Match `ch` against the bracket expression that starts at `pat[start]`.
/// Returns the index just past its `]` on a match, null otherwise (including a
/// malformed expression, which `isValid` has already rejected for the pattern
/// as a whole).
fn matchClass(pat: []const u8, start: usize, ch: u8) ?usize {
    var i = start + 1;
    var negate = false;
    if (i < pat.len and (pat[i] == '!' or pat[i] == '^')) {
        negate = true;
        i += 1;
    }
    var hit = false;
    var first = true;
    while (i < pat.len) {
        if (pat[i] == ']' and !first) {
            return if (hit != negate) i + 1 else null;
        }
        first = false;
        const lo = blk: {
            if (pat[i] == '\\' and i + 1 < pat.len) {
                i += 2;
                break :blk pat[i - 1];
            }
            i += 1;
            break :blk pat[i - 1];
        };
        // `a-z`, but a `-` right before the terminator is a literal member.
        if (i + 1 < pat.len and pat[i] == '-' and pat[i + 1] != ']') {
            i += 1;
            const hi = blk: {
                if (pat[i] == '\\' and i + 1 < pat.len) {
                    i += 2;
                    break :blk pat[i - 1];
                }
                i += 1;
                break :blk pat[i - 1];
            };
            if (ch >= lo and ch <= hi) hit = true;
        } else if (ch == lo) {
            hit = true;
        }
    }
    return null;
}

/// The index of the first `/` that is not backslash-escaped, or null.
fn firstUnescapedSlash(pat: []const u8) ?usize {
    var i: usize = 0;
    while (i < pat.len) {
        if (pat[i] == '\\') {
            i += 2;
            continue;
        }
        if (pat[i] == '/') return i;
        i += 1;
    }
    return null;
}

/// When `pat` carries no wildcard, does it name `target` itself or a directory
/// `target` lives under? The escapes are walked against `target` rather than
/// unescaped into a buffer, so the matcher keeps no scratch state and stays
/// safe to call from several threads.
fn literalCovers(pat: []const u8, target: []const u8) bool {
    var pi: usize = 0;
    var ti: usize = 0;
    while (pi < pat.len) {
        switch (pat[pi]) {
            // A wildcard: not this shortcut's business.
            '*', '?', '[' => return false,
            '\\' => {
                if (pi + 1 >= pat.len) return false;
                if (ti >= target.len or target[ti] != pat[pi + 1]) return false;
                pi += 2;
                ti += 1;
            },
            else => {
                if (ti >= target.len or target[ti] != pat[pi]) return false;
                pi += 1;
                ti += 1;
            },
        }
    }
    if (ti == target.len) return true;
    return target[ti] == '/';
}

// ===========================================================================
// Brace expansion
// ===========================================================================

const Group = struct { start: usize, end: usize };

/// The first brace group in `pat` that actually expands: `{` ... `}` with at
/// least one top-level `,`. A `{a}` or an unclosed `{` is a literal brace, as
/// in the shell.
fn findGroup(pat: []const u8) ?Group {
    var i: usize = 0;
    while (i < pat.len) {
        if (pat[i] == '\\') {
            i += 2;
            continue;
        }
        if (pat[i] != '{') {
            i += 1;
            continue;
        }
        var depth: usize = 1;
        var has_comma = false;
        var j = i + 1;
        while (j < pat.len) {
            if (pat[j] == '\\') {
                j += 2;
                continue;
            }
            if (pat[j] == '{') {
                depth += 1;
            } else if (pat[j] == '}') {
                depth -= 1;
                if (depth == 0) break;
            } else if (pat[j] == ',' and depth == 1) {
                has_comma = true;
            }
            j += 1;
        }
        if (j < pat.len and depth == 0 and has_comma) return .{ .start = i, .end = j };
        i += 1;
    }
    return null;
}

/// Splits a group's body on its top-level commas.
const AlternativeIterator = struct {
    text: []const u8,
    pos: usize = 0,
    done: bool = false,

    fn next(self: *AlternativeIterator) ?[]const u8 {
        if (self.done) return null;
        const start = self.pos;
        var depth: usize = 0;
        var i = self.pos;
        while (i < self.text.len) {
            if (self.text[i] == '\\') {
                i += 2;
                continue;
            }
            switch (self.text[i]) {
                '{' => depth += 1,
                '}' => if (depth > 0) {
                    depth -= 1;
                },
                ',' => if (depth == 0) {
                    self.pos = i + 1;
                    return self.text[start..i];
                },
                else => {},
            }
            i += 1;
        }
        self.done = true;
        return self.text[start..self.text.len];
    }
};

// ===========================================================================
// Tests
// ===========================================================================

const testing = std.testing;

test "matches: the documented pattern table" {
    // `**/*.ts`: .ts files anywhere under the base directory.
    try testing.expect(matches("**/*.ts", "app.ts"));
    try testing.expect(matches("**/*.ts", "src/app.ts"));
    try testing.expect(matches("**/*.ts", "src/deep/app.ts"));
    try testing.expect(!matches("**/*.ts", "src/app.tsx"));

    // `src/**/*`: all files under the base directory's src/.
    try testing.expect(matches("src/**/*", "src/app.ts"));
    try testing.expect(matches("src/**/*", "src/a/b/app.ts"));
    try testing.expect(!matches("src/**/*", "lib/app.ts"));

    // `*.md`: .md files ANYWHERE under the base directory.
    try testing.expect(matches("*.md", "top.md"));
    try testing.expect(matches("*.md", "docs/note.md"));
    try testing.expect(matches("*.md", "a/b/c/note.md"));
    try testing.expect(!matches("*.md", "docs/note.txt"));

    // `/*.md`: directly in the base directory, NOT in subfolders.
    try testing.expect(matches("/*.md", "top.md"));
    try testing.expect(!matches("/*.md", "docs/note.md"));
    try testing.expect(!matches("/*.md", "a/b/note.md"));

    // `src/components/*.tsx`: directly in that directory, not below it.
    try testing.expect(matches("src/components/*.tsx", "src/components/Button.tsx"));
    try testing.expect(!matches("src/components/*.tsx", "src/components/forms/Button.tsx"));
    try testing.expect(!matches("src/components/*.tsx", "src/Button.tsx"));
}

test "matches: ** covers zero directories and the directory itself" {
    // Every documented example of a path-scoped rule is written `src/**/*.ts`
    // and is expected to cover the files directly in `src/` too.
    try testing.expect(matches("src/**/*.ts", "src/app.ts"));
    try testing.expect(matches("src/**/*.ts", "src/api/handler.ts"));
    try testing.expect(matches("src/api/**/*.ts", "src/api/v1/deep/h.ts"));
    try testing.expect(!matches("src/**/*.ts", "docs/readme.md"));
    // A trailing `/**` keeps naming its own directory, so a rule scoped to
    // `src/api/**` is in scope at `src/api`.
    try testing.expect(matches("src/api/**", "src/api"));
    try testing.expect(matches("src/api/**", "src/api/v1/h.ts"));
    // A wildcard-free pattern covers everything under it the same way.
    try testing.expect(matches("src/api", "src/api/handler.ts"));
    try testing.expect(matches("src/api", "src/api"));
    try testing.expect(!matches("src/api", "src/apifoo/handler.ts"));
}

test "matches: * and ? stay inside one segment" {
    try testing.expect(!matches("src/*.ts", "src/a/b.ts"));
    try testing.expect(matches("src/*.ts", "src/b.ts"));
    try testing.expect(!matches("src/?.ts", "src/ab.ts"));
    try testing.expect(matches("src/?.ts", "src/a.ts"));
    // The base directory itself is the empty target: a specific pattern must
    // not claim it.
    try testing.expect(!matches("src/**/*.ts", ""));
    try testing.expect(!matches("/*.md", ""));
}

test "matches: bracket expressions, valid and not" {
    try testing.expect(matches("src/[abc].ts", "src/b.ts"));
    try testing.expect(!matches("src/[abc].ts", "src/d.ts"));
    try testing.expect(matches("src/[a-c]*.ts", "src/bob.ts"));
    try testing.expect(matches("src/[!a-c]*.ts", "src/zed.ts"));
    try testing.expect(!matches("src/[!a-c]*.ts", "src/bob.ts"));
    try testing.expect(matches("[]].ts", "].ts"));

    // "A pattern with a `[` that can't be read as a bracket expression, such
    // as `photos [2024/**`, is invalid: it matches nothing." Including the
    // directory it looks like it names -- an invalid pattern gets no
    // literal/containment fallback, or it would scope the rule to exactly the
    // files it is documented to miss.
    try testing.expect(!isValid("photos [2024/**"));
    try testing.expect(!matches("photos [2024/**", "photos [2024/shot.txt"));
    try testing.expect(!matches("photos [2024/**", "photos [2024"));
    try testing.expect(!matches("photos [2024/**", "anything/else.txt"));
}

test "matches: a backslash escapes the next character" {
    // "To match a literal `[` in a file name, escape it inside single quotes,
    // as in `'photos \[2024/**'`." YAML single quotes pass the backslash
    // through, so the pattern reaching us still carries it.
    try testing.expect(isValid("photos \\[2024/**"));
    try testing.expect(matches("photos \\[2024/**", "photos [2024/shot.txt"));
    try testing.expect(matches("photos \\[2024/**", "photos [2024"));
    try testing.expect(!matches("photos \\[2024/**", "photos 2024/shot.txt"));
    // The escape is not a wildcard: it matches that one character only.
    try testing.expect(matches("a\\*b.ts", "a*b.ts"));
    try testing.expect(!matches("a\\*b.ts", "axb.ts"));
}

test "isMatchAll recognises only the unconditional patterns" {
    try testing.expect(isMatchAll("**"));
    try testing.expect(isMatchAll("/**"));
    try testing.expect(!isMatchAll("src/**"));
    try testing.expect(!isMatchAll("*.md"));
}

/// `expandBraces` over one pattern, as a sorted, newline-joined string.
fn expandToString(allocator: Allocator, pattern: []const u8) ![]u8 {
    var budget: ExpansionBudget = .{};
    var list: std.array_list.Managed([]const u8) = .init(allocator);
    defer {
        for (list.items) |p| allocator.free(p);
        list.deinit();
    }
    try expandBraces(allocator, pattern, &budget, &list);
    std.mem.sort([]const u8, list.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);
    return std.mem.join(allocator, "\n", list.items);
}

test "expandBraces multiplies each group out" {
    const a = testing.allocator;
    {
        const got = try expandToString(a, "src/**/*.{ts,tsx}");
        defer a.free(got);
        try testing.expectEqualStrings("src/**/*.ts\nsrc/**/*.tsx", got);
    }
    {
        // "`{a,b}/{c,d}/*.{ts,tsx}` to eight".
        const got = try expandToString(a, "{a,b}/{c,d}/*.{ts,tsx}");
        defer a.free(got);
        var it = std.mem.splitScalar(u8, got, '\n');
        var n: usize = 0;
        while (it.next()) |_| n += 1;
        try testing.expectEqual(@as(usize, 8), n);
        try testing.expect(std.mem.indexOf(u8, got, "a/c/*.ts") != null);
        try testing.expect(std.mem.indexOf(u8, got, "b/d/*.tsx") != null);
    }
    {
        // No group: through untouched, and NOT charged to the budget.
        const got = try expandToString(a, "lib/**/*.ts");
        defer a.free(got);
        try testing.expectEqualStrings("lib/**/*.ts", got);
    }
    {
        // A single alternative is a literal brace, as in the shell.
        const got = try expandToString(a, "src/{only}.ts");
        defer a.free(got);
        try testing.expectEqualStrings("src/{only}.ts", got);
    }
    {
        // Nested groups expand from the outside in.
        const got = try expandToString(a, "{a,b{c,d}}.ts");
        defer a.free(got);
        try testing.expectEqualStrings("a.ts\nbc.ts\nbd.ts", got);
    }
}

test "expandBraces: the paths list shares one budget and overruns go unexpanded" {
    const a = testing.allocator;
    var budget: ExpansionBudget = .{};
    var list: std.array_list.Managed([]const u8) = .init(a);
    defer {
        for (list.items) |p| a.free(p);
        list.deinit();
    }

    // A brace-free pattern does not count against the budget.
    try expandBraces(a, "lib/**/*.ts", &budget, &list);
    try testing.expectEqual(MAX_EXPANDED_PATTERNS, budget.patterns_left);

    // A two-way group charges two.
    try expandBraces(a, "src/*.{ts,tsx}", &budget, &list);
    try testing.expectEqual(MAX_EXPANDED_PATTERNS - 2, budget.patterns_left);

    // A pattern that would blow the budget on its own (2^12 = 4096 > 1000) is
    // used unexpanded, and the budget is untouched.
    const left_before = budget.patterns_left;
    const huge = "{a,b}{a,b}{a,b}{a,b}{a,b}{a,b}{a,b}{a,b}{a,b}{a,b}{a,b}{a,b}.ts";
    try expandBraces(a, huge, &budget, &list);
    try testing.expectEqual(left_before, budget.patterns_left);
    try testing.expectEqualStrings(huge, list.items[list.items.len - 1]);
    // ...and its literal braces match no real file.
    try testing.expect(!matches(huge, "ab.ts"));
}

test "matches: a pathological pattern terminates" {
    // Several `**` segments against a deep path: bounded by the step budget,
    // so this returns rather than searching.
    try testing.expect(!matches(
        "**/**/**/**/**/**/**/**/nope.ts",
        "a/b/c/d/e/f/g/h/i/j/k/l/m/n/o/p/q/r/s/t/u/v/w/x/y/z.ts",
    ));
}
