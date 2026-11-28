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
//! `core/mini_regex` for content matching and `core/skill_visibility.globMatch`
//! for path matching. It is deliberately NOT a ripgrep clone -- it is the
//! answer to "search still has to work". Output is shaped exactly like the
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
const path_glob = @import("../core/skill_visibility.zig");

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

pub const PatternError = error{UnsupportedSyntax};

/// Rewrite the PCRE shorthand classes `mini_regex` does not know into classes
/// it does, and refuse anything else it would silently mis-read.
///
/// `mini_regex` treats `\x` as "literal x", so a pattern containing `\d`
/// would match the letter `d` -- a wrong answer presented as a right one.
/// Translating the common shorthands covers most real search patterns;
/// everything left over (`{n,m}` repetition, `\b`, lookaround, backreferences)
/// is reported to the caller, which then says ripgrep is needed.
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
                'b', 'B', 'A', 'z', 'Z', 'k', 'p', 'P', 'u', 'x' => {
                    unsupported.* = switch (n) {
                        'b', 'B' => "word boundary (\\b)",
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
            '{' => {
                unsupported.* = "counted repetition ({n,m})";
                return error.UnsupportedSyntax;
            },
            else => try out.append(c),
        }
    }
    return out.toOwnedSlice();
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

pub const GlobRequest = struct {
    /// Absolute directory to walk.
    root_abs: []const u8,
    /// How the root should appear in the emitted paths.
    display_root: []const u8,
    /// Glob applied to each path (full path first, then basename).
    pattern: []const u8,
    max_results: usize,
    limits: Limits = .{},
};

/// Glob fallback: newline-separated paths, in the shape `rg --files -g` emits
/// so the caller's mtime sort and clipping still apply.
pub fn globFiles(allocator: std.mem.Allocator, req: GlobRequest) ![]u8 {
    var found = try collectFiles(allocator, req.root_abs, req.display_root, req.limits);
    defer freeFound(allocator, &found);

    var out = std.array_list.Managed(u8).init(allocator);
    errdefer out.deinit();
    var kept: usize = 0;
    for (found.items) |f| {
        if (req.pattern.len > 0 and !path_glob.globMatch(req.pattern, f.display)) continue;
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
    /// Path glob filter (ripgrep's `--glob`).
    glob: []const u8 = "",
    /// Language filter (ripgrep's `--type`).
    type_filter: []const u8 = "",
    before_lines: usize = 0,
    after_lines: usize = 0,
    output_mode: OutputMode = .content,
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

    var out = std.array_list.Managed(u8).init(allocator);
    errdefer out.deinit();

    var total_read: u64 = 0;
    for (found.items) |f| {
        if (out.items.len >= req.limits.max_output_bytes) break;
        if (total_read >= req.limits.max_total_bytes) break;
        if (req.glob.len > 0 and !path_glob.globMatch(req.glob, f.display)) continue;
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

// ===========================================================================
// Tests
// ===========================================================================

const testing = std.testing;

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

test "translatePattern refuses syntax it would otherwise mis-read" {
    // `\b` would be read by mini_regex as a literal `b`, and `{2,3}` as
    // literal braces -- both are wrong answers dressed as right ones.
    var what: []const u8 = "";
    try testing.expectError(error.UnsupportedSyntax, translatePattern(testing.allocator, "\\bword\\b", &what));
    try testing.expect(std.mem.indexOf(u8, what, "word boundary") != null);

    try testing.expectError(error.UnsupportedSyntax, translatePattern(testing.allocator, "a{2,3}", &what));
    try testing.expect(std.mem.indexOf(u8, what, "counted repetition") != null);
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

test "grepContent refuses an unsupported pattern rather than answering wrongly" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "a.txt", .data = "word\n" });
    const root = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);

    const res = try grepContent(testing.allocator, .{
        .root_abs = root,
        .display_root = ".",
        .pattern = "\\bword\\b",
        .max_results = 10,
    });
    defer testing.allocator.free(res.unsupported);
    try testing.expect(std.mem.indexOf(u8, res.unsupported, "word boundary") != null);
    try testing.expect(std.mem.indexOf(u8, res.unsupported, "Install ripgrep") != null);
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
