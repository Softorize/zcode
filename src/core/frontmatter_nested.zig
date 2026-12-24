const std = @import("std");

/// Converts one NESTED frontmatter key -- an indented YAML block, not a single
/// `key: value` line -- into JSON text, so a caller can hand it to the ordinary
/// `std.json` parser it already uses for the same data in a config file.
///
/// `frontmatter.zig` deliberately stops at flat scalars and lists, and
/// `skill_types.jsonObjectFrom` only recognises a value the author already
/// wrote as inline JSON (`key: {...}`). Neither covers the shape an agent file
/// uses for `mcpServers:`, which is the documented spelling:
///
///     mcpServers:
///       github:
///         type: stdio
///         command: npx
///         args: ["-y", "@modelcontextprotocol/server-github"]
///         env:
///           GITHUB_TOKEN: ${GITHUB_TOKEN}
///
/// The supported subset is exactly what hand-written frontmatter needs:
/// indentation-nested mappings, block sequences (`- item`), inline flow
/// sequences (`[a, b]`), and scalars (quoted strings, bare strings, integers,
/// `true`/`false`, `null`). A value the author wrote as inline JSON (`{...}`)
/// is passed through. Anything outside the subset converts to something the
/// JSON parser then rejects, which leaves the caller with "no entries" rather
/// than a half-read one -- the fail-closed outcome for a block whose entries
/// name a command to spawn.
///
/// Returns null when `key` is absent or has no block to convert. The caller
/// owns the returned text.
pub fn blockToJson(
    allocator: std.mem.Allocator,
    fm: []const u8,
    key: []const u8,
) !?[]u8 {
    var lines: std.ArrayList(Line) = .empty;
    defer lines.deinit(allocator);

    if ((try collectBlock(allocator, &lines, fm, key)) == null) return null;
    if (lines.items.len == 0) return null;

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    var idx: usize = 0;
    try emitValue(allocator, &out, lines.items, &idx, lines.items[0].indent, 0);
    return try out.toOwnedSlice(allocator);
}

/// One significant frontmatter line: its indentation column and its trimmed
/// text. A `- ` block-sequence dash becomes its own marker line followed by a
/// synthetic line holding whatever came after it, which is what lets the same
/// recursive walk handle `- key: value` and a dash with its mapping on the
/// lines below.
const Line = struct {
    indent: usize,
    text: []const u8,
    is_item: bool,
};

/// Append the significant lines of `key`'s indented block to `out` and return
/// the key line's own indentation. Returns null when the key is missing, is not
/// a top-level frontmatter key, or carries an inline value instead of a block.
fn collectBlock(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(Line),
    fm: []const u8,
    key: []const u8,
) !?usize {
    var it = std.mem.splitScalar(u8, fm, '\n');
    var found = false;
    var key_indent: usize = 0;

    while (it.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, " \t\r");
        const trimmed = std.mem.trimStart(u8, line, " \t");
        if (trimmed.len == 0) continue;
        if (trimmed[0] == '#') continue;
        const indent = line.len - trimmed.len;

        if (!found) {
            const split = mappingSplit(trimmed) orelse continue;
            if (!std.mem.eql(u8, split.key, key)) continue;
            // An inline value is not a block: `jsonObjectFrom` and
            // `frontmatter.getValue` already cover that spelling.
            if (split.rest.len > 0) return null;
            found = true;
            key_indent = indent;
            continue;
        }

        // The block ends at the first significant line that is not deeper than
        // the key.
        if (indent <= key_indent) break;
        try appendLine(allocator, out, indent, trimmed);
    }

    return if (found) key_indent else null;
}

fn appendLine(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(Line),
    indent: usize,
    trimmed: []const u8,
) !void {
    if (trimmed[0] == '-' and (trimmed.len == 1 or trimmed[1] == ' ' or trimmed[1] == '\t')) {
        try out.append(allocator, .{ .indent = indent, .text = "-", .is_item = true });
        const rest = std.mem.trim(u8, trimmed[1..], " \t");
        if (rest.len > 0) {
            // The dash's own content sits two columns in, so a following line
            // written flush with it (`  - a: 1` / `    b: 2`) joins the same
            // mapping while a more-indented one nests under it.
            try out.append(allocator, .{ .indent = indent + 2, .text = rest, .is_item = false });
        }
        return;
    }
    try out.append(allocator, .{ .indent = indent, .text = trimmed, .is_item = false });
}

const Split = struct { key: []const u8, rest: []const u8 };

/// Split a mapping line, using YAML's own rule: the separator is a colon
/// followed by whitespace, or a colon at end of line. That is what keeps a
/// bare `https://example.com` sequence item from being read as the key
/// `https` -- splitting on the first colon anywhere did exactly that.
fn mappingSplit(trimmed: []const u8) ?Split {
    if (std.mem.endsWith(u8, trimmed, ":")) {
        const k = std.mem.trim(u8, trimmed[0 .. trimmed.len - 1], " \t");
        if (k.len == 0) return null;
        return .{ .key = k, .rest = "" };
    }
    const sep = std.mem.indexOf(u8, trimmed, ": ") orelse return null;
    const k = std.mem.trim(u8, trimmed[0..sep], " \t");
    if (k.len == 0) return null;
    return .{ .key = k, .rest = std.mem.trim(u8, trimmed[sep + 2 ..], " \t") };
}

/// A hand-written frontmatter block has no business nesting deeper than this,
/// and the cap keeps a pathological file from recursing without bound.
const max_depth = 12;

fn emitValue(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    lines: []const Line,
    idx: *usize,
    base: usize,
    depth: usize,
) std.mem.Allocator.Error!void {
    if (depth >= max_depth) {
        // Deliberately invalid JSON: the caller's parse fails and it reads the
        // block as empty rather than as a truncated prefix of itself.
        try out.appendSlice(allocator, "<<nesting too deep>>");
        skipDeeper(lines, idx, base);
        return;
    }
    if (idx.* >= lines.len) {
        try out.appendSlice(allocator, "null");
        return;
    }
    if (lines[idx.*].is_item) return emitSequence(allocator, out, lines, idx, base, depth);
    if (mappingSplit(lines[idx.*].text) != null) return emitMapping(allocator, out, lines, idx, base, depth);

    // A lone scalar, which is what a `- value` sequence item resolves to.
    try emitScalar(allocator, out, lines[idx.*].text);
    idx.* += 1;
    skipDeeper(lines, idx, base);
}

/// Drop lines that belong to a value we have finished with, so a malformed
/// block cannot leave the walk pointing into the middle of a nested level.
fn skipDeeper(lines: []const Line, idx: *usize, base: usize) void {
    while (idx.* < lines.len and lines[idx.*].indent > base) idx.* += 1;
}

fn emitSequence(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    lines: []const Line,
    idx: *usize,
    base: usize,
    depth: usize,
) std.mem.Allocator.Error!void {
    try out.append(allocator, '[');
    var first = true;
    while (idx.* < lines.len and lines[idx.*].indent == base and lines[idx.*].is_item) {
        if (!first) try out.append(allocator, ',');
        first = false;
        idx.* += 1; // the dash marker itself
        if (idx.* < lines.len and lines[idx.*].indent > base) {
            try emitValue(allocator, out, lines, idx, lines[idx.*].indent, depth + 1);
        } else {
            try out.appendSlice(allocator, "null");
        }
    }
    try out.append(allocator, ']');
}

fn emitMapping(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    lines: []const Line,
    idx: *usize,
    base: usize,
    depth: usize,
) std.mem.Allocator.Error!void {
    try out.append(allocator, '{');
    var first = true;
    while (idx.* < lines.len and lines[idx.*].indent == base and !lines[idx.*].is_item) {
        const split = mappingSplit(lines[idx.*].text) orelse break;
        if (!first) try out.append(allocator, ',');
        first = false;
        try writeJsonString(allocator, out, stripWrappingQuotes(split.key));
        try out.append(allocator, ':');
        idx.* += 1;
        if (split.rest.len > 0) {
            try emitInline(allocator, out, split.rest);
            skipDeeper(lines, idx, base);
        } else if (idx.* < lines.len and lines[idx.*].indent > base) {
            try emitValue(allocator, out, lines, idx, lines[idx.*].indent, depth + 1);
        } else {
            try out.appendSlice(allocator, "null");
        }
    }
    try out.append(allocator, '}');
}

/// An inline value written after `key: ` -- a flow sequence, an inline JSON
/// object, or a scalar.
fn emitInline(allocator: std.mem.Allocator, out: *std.ArrayList(u8), raw: []const u8) !void {
    const v = std.mem.trim(u8, raw, " \t");
    if (v.len >= 2 and v[0] == '[' and v[v.len - 1] == ']') {
        try out.append(allocator, '[');
        var it = std.mem.splitScalar(u8, v[1 .. v.len - 1], ',');
        var first = true;
        while (it.next()) |part| {
            const item = std.mem.trim(u8, part, " \t");
            if (item.len == 0) continue;
            if (!first) try out.append(allocator, ',');
            first = false;
            try emitScalar(allocator, out, item);
        }
        try out.append(allocator, ']');
        return;
    }
    if (v.len >= 2 and v[0] == '{' and v[v.len - 1] == '}') {
        // Already inline JSON (or close enough that the JSON parser decides).
        try out.appendSlice(allocator, v);
        return;
    }
    try emitScalar(allocator, out, v);
}

fn emitScalar(allocator: std.mem.Allocator, out: *std.ArrayList(u8), raw: []const u8) !void {
    const v = std.mem.trim(u8, raw, " \t");
    const unquoted = stripWrappingQuotes(v);
    if (unquoted.len == v.len) {
        // Bare, so a YAML keyword or number keeps its type.
        if (std.mem.eql(u8, v, "true") or std.mem.eql(u8, v, "false")) {
            try out.appendSlice(allocator, v);
            return;
        }
        if (std.mem.eql(u8, v, "null") or std.mem.eql(u8, v, "~")) {
            try out.appendSlice(allocator, "null");
            return;
        }
        if (isInteger(v)) {
            try out.appendSlice(allocator, v);
            return;
        }
    }
    try writeJsonString(allocator, out, unquoted);
}

fn isInteger(v: []const u8) bool {
    if (v.len == 0) return false;
    var i: usize = 0;
    if (v[0] == '-' or v[0] == '+') i = 1;
    if (i >= v.len) return false;
    while (i < v.len) : (i += 1) {
        if (!std.ascii.isDigit(v[i])) return false;
    }
    return true;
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

fn writeJsonString(allocator: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try out.append(allocator, '"');
    for (s) |c| switch (c) {
        '"' => try out.appendSlice(allocator, "\\\""),
        '\\' => try out.appendSlice(allocator, "\\\\"),
        '\n' => try out.appendSlice(allocator, "\\n"),
        '\r' => try out.appendSlice(allocator, "\\r"),
        '\t' => try out.appendSlice(allocator, "\\t"),
        else => {
            if (c < 0x20) {
                var buf: [6]u8 = undefined;
                const hex = std.fmt.bufPrint(&buf, "\\u{x:0>4}", .{c}) catch continue;
                try out.appendSlice(allocator, hex);
            } else {
                try out.append(allocator, c);
            }
        },
    };
    try out.append(allocator, '"');
}

// ── Tests ─────────────────────────────────────────────────────────

const testing = std.testing;

test "blockToJson converts a nested mapping with a flow sequence and an env block" {
    const fm =
        "name: helper\n" ++
        "mcpServers:\n" ++
        "  github:\n" ++
        "    type: stdio\n" ++
        "    command: npx\n" ++
        "    args: [\"-y\", \"server-github\"]\n" ++
        "    env:\n" ++
        "      TOKEN: abc\n" ++
        "    alwaysLoad: true\n" ++
        "    timeout: 5000\n" ++
        "description: after the block\n";

    const json = (try blockToJson(testing.allocator, fm, "mcpServers")).?;
    defer testing.allocator.free(json);

    try testing.expectEqualStrings(
        "{\"github\":{\"type\":\"stdio\",\"command\":\"npx\",\"args\":[\"-y\",\"server-github\"]," ++
            "\"env\":{\"TOKEN\":\"abc\"},\"alwaysLoad\":true,\"timeout\":5000}}",
        json,
    );

    // And it really parses.
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();
    try testing.expect(parsed.value.object.get("github") != null);
}

test "blockToJson converts a block sequence of single-key mappings" {
    const fm =
        "mcpServers:\n" ++
        "  - inline:\n" ++
        "      type: stdio\n" ++
        "      command: python3\n" ++
        "      args: [\"-u\", \"s.py\"]\n";

    const json = (try blockToJson(testing.allocator, fm, "mcpServers")).?;
    defer testing.allocator.free(json);
    try testing.expectEqualStrings(
        "[{\"inline\":{\"type\":\"stdio\",\"command\":\"python3\",\"args\":[\"-u\",\"s.py\"]}}]",
        json,
    );
}

test "blockToJson keeps a url scalar whole instead of splitting on its scheme colon" {
    const fm =
        "mcpServers:\n" ++
        "  remote:\n" ++
        "    type: http\n" ++
        "    url: https://example.com/mcp\n";

    const json = (try blockToJson(testing.allocator, fm, "mcpServers")).?;
    defer testing.allocator.free(json);
    try testing.expectEqualStrings(
        "{\"remote\":{\"type\":\"http\",\"url\":\"https://example.com/mcp\"}}",
        json,
    );
}

test "blockToJson parses a scalar block sequence" {
    const fm = "roots:\n  - one\n  - \"two\"\n  - https://three\n";
    const json = (try blockToJson(testing.allocator, fm, "roots")).?;
    defer testing.allocator.free(json);
    try testing.expectEqualStrings("[\"one\",\"two\",\"https://three\"]", json);
}

test "blockToJson returns null for a missing key, an inline value and an empty block" {
    try testing.expect((try blockToJson(testing.allocator, "name: x\n", "mcpServers")) == null);
    try testing.expect((try blockToJson(testing.allocator, "mcpServers: {\"a\":1}\n", "mcpServers")) == null);
    try testing.expect((try blockToJson(testing.allocator, "mcpServers:\nname: x\n", "mcpServers")) == null);
}

test "blockToJson ignores comments and stops at the next top-level key" {
    const fm =
        "mcpServers:\n" ++
        "  # a comment inside the block\n" ++
        "  a:\n" ++
        "    command: x\n" ++
        "tools: Read\n" ++
        "  command: not-mine\n";
    const json = (try blockToJson(testing.allocator, fm, "mcpServers")).?;
    defer testing.allocator.free(json);
    try testing.expectEqualStrings("{\"a\":{\"command\":\"x\"}}", json);
}

test "blockToJson escapes a value that would otherwise break the JSON" {
    const fm = "mcpServers:\n  a:\n    command: \"say \\\"hi\\\"\"\n";
    const json = (try blockToJson(testing.allocator, fm, "mcpServers")).?;
    defer testing.allocator.free(json);
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();
    try testing.expect(parsed.value.object.get("a").?.object.get("command") != null);
}
