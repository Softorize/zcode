const std = @import("std");

/// Minimal markdown frontmatter parser, ported in spirit from
/// claude-code-main/src/utils/frontmatterParser.ts. zcode has at least
/// two ad-hoc parsers (output_styles, memory) that each re-implement
/// the "split on `---\\n`, then walk key: value lines" idiom with
/// slightly different edge-case handling. This module consolidates
/// the core extract/get helpers so every caller gets the same set of
/// behaviours:
///
///   * Works on both `\\n` and `\\r\\n` line endings
///   * Tolerates leading whitespace on the closing `---` fence
///   * Strips trailing CR on values
///   * Strips surrounding single/double quotes
///   * Skips comment lines (`# ...`)
///   * Returns nulls when the frontmatter block is malformed or absent
///
/// Out of scope: YAML list values (`key: [a, b]`) and multi-line block
/// scalars (`key: |`). Callers that need those parse the raw body
/// themselves. The shared parser is deliberately small so it stays
/// usable from any call site without pulling in a full YAML engine.
pub const Block = struct {
    /// Raw bytes of the frontmatter block between the `---` fences,
    /// NOT including the fences themselves or surrounding newlines.
    body: []const u8,
    /// The markdown content after the closing fence, trimmed of
    /// leading `\\r\\n` whitespace but not trailing.
    rest: []const u8,
};

/// Extract the frontmatter block from `raw`. Returns null when the
/// input does not start with a `---` fence or the closing fence is
/// missing. The returned slices alias into `raw` so callers do not
/// need to free them.
pub fn extract(raw: []const u8) ?Block {
    // Opening fence: either "---\n" or "---\r\n", must be at offset 0.
    const nl: usize = blk: {
        if (std.mem.startsWith(u8, raw, "---\n")) break :blk 4;
        if (std.mem.startsWith(u8, raw, "---\r\n")) break :blk 5;
        return null;
    };
    const body_start = nl;

    // Closing fence: "\n---\n" / "\n---\r\n" / "\n---" at EOF. Scan
    // from body_start forward.
    var cursor: usize = body_start;
    while (cursor < raw.len) {
        const line_start = cursor;
        const line_end = std.mem.indexOfScalarPos(u8, raw, cursor, '\n') orelse raw.len;
        const line = std.mem.trimEnd(u8, raw[line_start..line_end], "\r");
        // Accept exactly "---" (no leading space) to match reference.
        if (std.mem.eql(u8, line, "---")) {
            const body_end = if (line_start == 0) 0 else line_start - 1;
            // body_end points at the newline BEFORE the closing fence.
            // Back it up to avoid including a trailing \\r from CRLF.
            var trimmed_end = body_end;
            if (trimmed_end < raw.len and trimmed_end > body_start and raw[trimmed_end] == '\n') {
                // already pointing at \n -- fine
            }
            if (trimmed_end > body_start and raw[trimmed_end - 1] == '\r') trimmed_end -= 1;
            const rest_start = if (line_end + 1 < raw.len) line_end + 1 else raw.len;
            const body_slice = if (trimmed_end > body_start) raw[body_start..trimmed_end] else raw[body_start..body_start];
            return .{
                .body = body_slice,
                .rest = std.mem.trimStart(u8, raw[rest_start..], "\r\n"),
            };
        }
        cursor = line_end + 1;
    }
    return null;
}

/// Look up a frontmatter key's value in the body slice produced by
/// `extract`. Returns null when the key is missing. Whitespace and
/// wrapping `'` or `"` quotes are stripped from the value. Lines that
/// start with `#` are treated as comments and skipped. Key lookups
/// are exact, case-sensitive matches.
pub fn getValue(body: []const u8, key: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        if (line[0] == '#') continue;
        const sep = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const line_key = std.mem.trim(u8, line[0..sep], " \t");
        if (!std.mem.eql(u8, line_key, key)) continue;
        const raw_value = std.mem.trim(u8, line[sep + 1 ..], " \t");
        return stripWrappingQuotes(raw_value);
    }
    return null;
}

/// Look up a frontmatter key whose value is a LIST, in any of the three
/// spellings YAML allows and that the documented rule/skill frontmatter uses:
///
///     paths: src/**/*.ts, docs/**            # inline, comma-separated
///     paths: ["src/**/*.ts", "docs/**"]      # inline flow sequence
///     paths:                                 # block sequence
///       - "src/**/*.ts"
///       - docs/**
///
/// `getValue` handles only the first, and returns the EMPTY STRING for the
/// block form (there is nothing after the colon on that line). That is why a
/// `paths:`-scoped rule written the way the docs write it -- as a block
/// sequence -- parsed to no patterns at all and so loaded unconditionally: the
/// gate was computed from an empty list, which means "load always".
///
/// Each returned item is trimmed and unquoted. Blank items and `#` comment
/// lines are skipped. Returns an empty slice when the key is absent or its
/// value has no items. Caller owns the slice and every item; free with
/// `freeList`.
pub fn getListValue(
    allocator: std.mem.Allocator,
    body: []const u8,
    key: []const u8,
) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |item| allocator.free(item);
        out.deinit(allocator);
    }

    var found_key = false;
    var in_block = false;
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, " \t\r");
        const trimmed = std.mem.trim(u8, line, " \t");
        if (trimmed.len == 0) {
            // A blank line does not end a block sequence in YAML, so keep
            // collecting.
            continue;
        }
        if (trimmed[0] == '#') continue;

        if (in_block) {
            if (trimmed[0] == '-') {
                try appendListItem(allocator, &out, trimmed[1..]);
                continue;
            }
            // Any non-item line at this point is the next key: the block ends.
            in_block = false;
            if (found_key) break;
        }

        const sep = std.mem.indexOfScalar(u8, trimmed, ':') orelse continue;
        const line_key = std.mem.trim(u8, trimmed[0..sep], " \t");
        if (!std.mem.eql(u8, line_key, key)) continue;

        found_key = true;
        const rest = std.mem.trim(u8, trimmed[sep + 1 ..], " \t");
        if (rest.len == 0) {
            // Block sequence: the items are on the following lines.
            in_block = true;
            continue;
        }
        try appendInlineItems(allocator, &out, rest);
        break;
    }

    return out.toOwnedSlice(allocator);
}

/// Free a list returned by `getListValue`.
pub fn freeList(allocator: std.mem.Allocator, items: []const []const u8) void {
    for (items) |item| allocator.free(item);
    allocator.free(items);
}

fn appendListItem(
    allocator: std.mem.Allocator,
    out: *std.ArrayList([]const u8),
    raw: []const u8,
) !void {
    const value = stripWrappingQuotes(std.mem.trim(u8, raw, " \t"));
    if (value.len == 0) return;
    try out.append(allocator, try allocator.dupe(u8, value));
}

/// Split an inline value into items. A flow sequence's `[` / `]` brackets are
/// stripped first, then the remainder is split on commas -- which also covers
/// the bare comma-separated spelling.
fn appendInlineItems(
    allocator: std.mem.Allocator,
    out: *std.ArrayList([]const u8),
    rest: []const u8,
) !void {
    var inner = rest;
    if (inner.len >= 2 and inner[0] == '[' and inner[inner.len - 1] == ']') {
        inner = std.mem.trim(u8, inner[1 .. inner.len - 1], " \t");
    }
    var it = std.mem.splitScalar(u8, inner, ',');
    while (it.next()) |part| {
        try appendListItem(allocator, out, part);
    }
}

fn stripWrappingQuotes(value: []const u8) []const u8 {
    if (value.len < 2) return value;
    const first = value[0];
    const last = value[value.len - 1];
    if ((first == '"' and last == '"') or (first == '\'' and last == '\'')) {
        return value[1 .. value.len - 1];
    }
    return value;
}

// ── Tests ─────────────────────────────────────────────────────────

const testing = std.testing;

test "extract returns body and rest for a well-formed block" {
    const raw = "---\nname: Explanatory\ndescription: Teaching-focused\n---\n# Heading\n\nBody text\n";
    const block = extract(raw).?;
    try testing.expect(std.mem.indexOf(u8, block.body, "name: Explanatory") != null);
    try testing.expect(std.mem.indexOf(u8, block.body, "description: Teaching-focused") != null);
    try testing.expect(std.mem.startsWith(u8, block.rest, "# Heading"));
}

test "extract handles CRLF line endings" {
    const raw = "---\r\nname: Foo\r\n---\r\nbody\r\n";
    const block = extract(raw).?;
    try testing.expect(std.mem.indexOf(u8, block.body, "name: Foo") != null);
    try testing.expectEqualStrings("body\r\n", block.rest);
}

test "extract returns null when the opening fence is missing" {
    const raw = "# Heading\n\nBody\n";
    try testing.expectEqual(@as(?Block, null), extract(raw));
}

test "extract returns null when the closing fence is missing" {
    const raw = "---\nname: Foo\nno closing fence\n";
    try testing.expectEqual(@as(?Block, null), extract(raw));
}

test "extract returns an empty body for an empty frontmatter block" {
    const raw = "---\n---\nbody\n";
    const block = extract(raw).?;
    try testing.expectEqualStrings("", block.body);
    try testing.expectEqualStrings("body\n", block.rest);
}

test "getValue returns the trimmed value for a key" {
    const body = "name: Explanatory\ndescription: Teaching-focused mode\nversion: 1\n";
    try testing.expectEqualStrings("Explanatory", getValue(body, "name").?);
    try testing.expectEqualStrings("Teaching-focused mode", getValue(body, "description").?);
    try testing.expectEqualStrings("1", getValue(body, "version").?);
}

test "getValue strips surrounding double and single quotes" {
    const body =
        \\name: "quoted string"
        \\other: 'single quoted'
        \\both: "not wrapping'
    ;
    try testing.expectEqualStrings("quoted string", getValue(body, "name").?);
    try testing.expectEqualStrings("single quoted", getValue(body, "other").?);
    // Mismatched quotes stay as-is
    try testing.expectEqualStrings("\"not wrapping'", getValue(body, "both").?);
}

test "getValue skips comment lines" {
    const body = "# this is a comment: not a key\nname: real name\n# more: comment\n";
    try testing.expectEqualStrings("real name", getValue(body, "name").?);
    try testing.expectEqual(@as(?[]const u8, null), getValue(body, "this is a comment"));
}

test "getValue returns null for a missing key" {
    const body = "name: Foo\n";
    try testing.expectEqual(@as(?[]const u8, null), getValue(body, "missing"));
}

test "getValue tolerates trailing CR bytes" {
    const body = "name: Foo\r\ndescription: Bar\r\n";
    try testing.expectEqualStrings("Foo", getValue(body, "name").?);
    try testing.expectEqualStrings("Bar", getValue(body, "description").?);
}

test "getValue returns empty string for bare key: (no value)" {
    const body = "name: \ndescription: Foo\n";
    try testing.expectEqualStrings("", getValue(body, "name").?);
    try testing.expectEqualStrings("Foo", getValue(body, "description").?);
}

test "getListValue parses a YAML block sequence" {
    const allocator = testing.allocator;
    // The spelling the docs use for a path-scoped rule. `getValue` sees only
    // the empty string after `paths:` here, which is what made the scoping
    // gate read as "no patterns" and load the rule unconditionally.
    const body = "paths:\n  - \"src/**/*.ts\"\n  - docs/**\ndescription: ignored\n";
    const items = try getListValue(allocator, body, "paths");
    defer freeList(allocator, items);

    try testing.expectEqual(@as(usize, 2), items.len);
    try testing.expectEqualStrings("src/**/*.ts", items[0]);
    try testing.expectEqualStrings("docs/**", items[1]);
}

test "getListValue parses an inline flow sequence and a bare comma list" {
    const allocator = testing.allocator;

    const flow = try getListValue(allocator, "paths: [\"a/**\", 'b/**']\n", "paths");
    defer freeList(allocator, flow);
    try testing.expectEqual(@as(usize, 2), flow.len);
    try testing.expectEqualStrings("a/**", flow[0]);
    try testing.expectEqualStrings("b/**", flow[1]);

    const bare = try getListValue(allocator, "paths: a/**, b/**\n", "paths");
    defer freeList(allocator, bare);
    try testing.expectEqual(@as(usize, 2), bare.len);
    try testing.expectEqualStrings("a/**", bare[0]);
    try testing.expectEqualStrings("b/**", bare[1]);
}

test "getListValue stops at the next key and ignores comments" {
    const allocator = testing.allocator;
    const body =
        "name: style\n" ++
        "paths:\n" ++
        "  # a comment inside the list\n" ++
        "  - one\n" ++
        "description: not a path\n" ++
        "  - two\n";
    const items = try getListValue(allocator, body, "paths");
    defer freeList(allocator, items);

    try testing.expectEqual(@as(usize, 1), items.len);
    try testing.expectEqualStrings("one", items[0]);
}

test "getListValue returns an empty list for a missing or empty key" {
    const allocator = testing.allocator;

    const missing = try getListValue(allocator, "name: x\n", "paths");
    defer freeList(allocator, missing);
    try testing.expectEqual(@as(usize, 0), missing.len);

    const empty_block = try getListValue(allocator, "paths:\nname: x\n", "paths");
    defer freeList(allocator, empty_block);
    try testing.expectEqual(@as(usize, 0), empty_block.len);
}
