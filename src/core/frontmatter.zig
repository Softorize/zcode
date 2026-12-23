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

/// Split an inline value into items. A flow sequence's `[` / `]` brackets, or
/// a quoted scalar's wrapping quotes, are stripped first, then the remainder
/// is split on commas -- which also covers the bare comma-separated spelling.
///
/// The quoted-scalar arm matters because the comma-separated spelling is a
/// plain YAML string and may be written as one: `tools: "Read, Grep"` is the
/// same two tools as `tools: Read, Grep`, and splitting before unquoting
/// would yield the items `"Read` and `Grep"` instead. A value cannot be both
/// a flow sequence and a quoted scalar, so the two arms are exclusive.
fn appendInlineItems(
    allocator: std.mem.Allocator,
    out: *std.ArrayList([]const u8),
    rest: []const u8,
) !void {
    var inner = rest;
    if (inner.len >= 2 and inner[0] == '[' and inner[inner.len - 1] == ']') {
        inner = std.mem.trim(u8, inner[1 .. inner.len - 1], " \t");
    } else if (wholeQuotedScalar(inner)) {
        inner = std.mem.trim(u8, inner[1 .. inner.len - 1], " \t");
    }
    var it = std.mem.splitScalar(u8, inner, ',');
    while (it.next()) |part| {
        try appendListItem(allocator, out, part);
    }
}

/// Decide whether the frontmatter `body` returned by `extract` is YAML that a
/// real parser would accept.
///
/// This is deliberately NOT a parser. Every reader in this module is a lenient
/// per-line scanner, which is the right trade for pulling one known key out of
/// a well-formed block -- but it means a block no YAML engine would accept can
/// still yield a confident-looking value. `getListValue` happily salvages
/// `src/**` out of the unterminated flow sequence `paths: ["src/**"`, and a
/// caller that is documented to *tolerate* an unparseable block then gates on
/// bytes no parser ever agreed to. This predicate answers the one narrow
/// question such a caller needs: "is this block definitely broken?"
///
/// Returns false only for errors that are unambiguous without a full YAML
/// engine:
///
///   * an unterminated flow collection (`paths: ["src/**"`), counting nesting
///     and ignoring brackets inside its quoted scalars
///   * an unterminated quoted scalar
///   * a tab in a line's indentation (YAML forbids it outright)
///   * a mapping entry at an indentation no parser accepts: deeper than a
///     preceding entry that already carried a scalar value, which is the
///     "mapping values are not allowed in this context" error
///   * a key that repeats inside the same block
///
/// Everything else is reported well-formed, because a false "broken" verdict
/// throws away a field the author really did write. Flow collections and
/// quoted scalars are only tracked where YAML actually starts one -- at the
/// first byte of a node -- so a plain scalar may still contain a stray `]` or
/// an apostrophe, exactly as YAML allows.
pub fn isWellFormed(body: []const u8) bool {
    var scan: WellFormedScan = .{};
    return scan.run(body);
}

const WellFormedScan = struct {
    /// Keys recorded for duplicate detection, innermost last. An entry is
    /// dropped once a line at or above its indentation closes its block.
    const max_keys = 64;

    const SeenKey = struct { indent: usize, name: []const u8 };

    const Flow = struct { depth: usize = 0, quote: ?u8 = null };

    const State = union(enum) {
        /// Ordinary block context: lines carry structure.
        block,
        /// Inside a flow collection that has not closed yet.
        flow: Flow,
        /// Inside a quoted scalar that has not closed yet; payload is the
        /// quote character.
        quoted: u8,
    };

    state: State = .block,
    /// Indentation of the most recent mapping entry that carried an inline
    /// scalar value. A mapping entry deeper than it cannot parse.
    scalar_key_indent: ?usize = null,
    /// While set, deeper-indented lines are a block scalar's literal text and
    /// carry no structure at all.
    block_scalar_indent: ?usize = null,
    seen: [max_keys]SeenKey = undefined,
    seen_len: usize = 0,
    /// More distinct keys than `seen` can hold: duplicate detection gives up
    /// rather than reporting a false duplicate.
    seen_overflowed: bool = false,

    fn run(self: *WellFormedScan, body: []const u8) bool {
        var lines = std.mem.splitScalar(u8, body, '\n');
        while (lines.next()) |raw_line| {
            if (!self.line(std.mem.trimEnd(u8, raw_line, "\r"))) return false;
        }
        return switch (self.state) {
            .block => true,
            // The block ended mid-collection or mid-string.
            .flow, .quoted => false,
        };
    }

    fn line(self: *WellFormedScan, text: []const u8) bool {
        switch (self.state) {
            .flow => return self.scanFlow(text, 0),
            .quoted => |quote| {
                if (closingQuote(text, 0, quote) != null) self.state = .block;
                return true;
            },
            .block => {},
        }

        var indent: usize = 0;
        while (indent < text.len and (text[indent] == ' ' or text[indent] == '\t')) : (indent += 1) {
            // A tab can never indent a YAML node.
            if (text[indent] == '\t') return false;
        }
        const content = std.mem.trimEnd(u8, text[indent..], " \t");
        if (content.len == 0) return true;

        if (self.block_scalar_indent) |block_indent| {
            if (indent > block_indent) return true;
            self.block_scalar_indent = null;
        }

        if (content[0] == '#') return true;

        // A node that opens with a flow indicator is a collection, not a
        // mapping entry: hand the whole line to the flow scanner.
        if (content[0] == '[' or content[0] == '{') return self.enterValue(content);

        // A block sequence entry carries no key of its own, and a mapping
        // nested inside it starts at the entry's content column -- a level
        // this scan does not model. So an entry clears the scalar-key state
        // instead of letting its own children look impossibly indented.
        if (content[0] == '-' and (content.len == 1 or content[1] == ' ')) {
            self.scalar_key_indent = null;
            self.dropKeysDeeperThan(indent);
            const item = std.mem.trimStart(u8, content[1..], " ");
            if (item.len == 0) return true;
            if (item[0] == '[' or item[0] == '{' or item[0] == '"' or item[0] == '\'') {
                return self.enterValue(item);
            }
            if (keyColon(item)) |colon| {
                return self.enterValue(std.mem.trimStart(u8, item[colon + 1 ..], " \t"));
            }
            return true;
        }

        const colon = keyColon(content) orelse {
            // Neither a mapping entry nor a sequence entry: a plain scalar's
            // continuation line, which adds no structure.
            return true;
        };

        if (self.scalar_key_indent) |scalar_indent| {
            // A mapping entry indented under an entry that already had a
            // scalar value: no parser accepts this.
            if (indent > scalar_indent) return false;
        }

        const name = std.mem.trimEnd(u8, content[0..colon], " \t");
        self.dropKeysDeeperThan(indent);
        if (self.sawKey(indent, name)) return false;
        self.recordKey(indent, name);

        var value = std.mem.trimStart(u8, content[colon + 1 ..], " \t");
        if (value.len != 0 and value[0] == '#') value = "";
        if (value.len == 0) {
            // A block (mapping, sequence or nothing at all) follows.
            self.scalar_key_indent = null;
            return true;
        }
        if (value[0] == '|' or value[0] == '>') {
            self.block_scalar_indent = indent;
            self.scalar_key_indent = null;
            return true;
        }
        self.scalar_key_indent = indent;
        return self.enterValue(value);
    }

    /// Begin a value in block context. Only a leading flow indicator or quote
    /// starts a construct that can span lines.
    fn enterValue(self: *WellFormedScan, value: []const u8) bool {
        if (value.len == 0) return true;
        switch (value[0]) {
            '[', '{' => {
                self.state = .{ .flow = .{} };
                return self.scanFlow(value, 0);
            },
            '"', '\'' => {
                if (closingQuote(value, 1, value[0]) == null) {
                    self.state = .{ .quoted = value[0] };
                }
                return true;
            },
            else => return true,
        }
    }

    /// Consume flow-collection bytes from `start`. Returns false only on a
    /// closer with no matching opener; an unfinished collection stays in
    /// `.flow` and continues on the next line.
    fn scanFlow(self: *WellFormedScan, text: []const u8, start: usize) bool {
        var flow: Flow = switch (self.state) {
            .flow => |f| f,
            else => return true,
        };
        var i = start;
        while (i < text.len) : (i += 1) {
            const ch = text[i];
            if (flow.quote) |quote| {
                if (quote == '"') {
                    if (ch == '\\') {
                        i += 1;
                        continue;
                    }
                    if (ch == '"') flow.quote = null;
                } else if (ch == '\'') {
                    if (i + 1 < text.len and text[i + 1] == '\'') {
                        i += 1;
                        continue;
                    }
                    flow.quote = null;
                }
                continue;
            }
            switch (ch) {
                '"', '\'' => flow.quote = ch,
                '[', '{' => flow.depth += 1,
                ']', '}' => {
                    if (flow.depth == 0) return false;
                    flow.depth -= 1;
                    if (flow.depth == 0) {
                        // The collection closed; whatever trails it on this
                        // line belongs to the enclosing node.
                        self.state = .block;
                        return true;
                    }
                },
                '#' => if (i == start or text[i - 1] == ' ' or text[i - 1] == '\t') break,
                else => {},
            }
        }
        self.state = .{ .flow = flow };
        return true;
    }

    fn dropKeysDeeperThan(self: *WellFormedScan, indent: usize) void {
        while (self.seen_len > 0 and self.seen[self.seen_len - 1].indent > indent) {
            self.seen_len -= 1;
        }
    }

    fn sawKey(self: *WellFormedScan, indent: usize, name: []const u8) bool {
        if (self.seen_overflowed) return false;
        for (self.seen[0..self.seen_len]) |entry| {
            if (entry.indent == indent and std.mem.eql(u8, entry.name, name)) return true;
        }
        return false;
    }

    fn recordKey(self: *WellFormedScan, indent: usize, name: []const u8) void {
        if (self.seen_len == max_keys) {
            self.seen_overflowed = true;
            return;
        }
        self.seen[self.seen_len] = .{ .indent = indent, .name = name };
        self.seen_len += 1;
    }
};

/// Index of the `:` that separates a mapping key from its value, i.e. the
/// first one followed by whitespace or end of line. A quoted key is skipped
/// over first so a colon inside it is not mistaken for the separator.
fn keyColon(content: []const u8) ?usize {
    var i: usize = 0;
    if (content[0] == '"' or content[0] == '\'') {
        i = (closingQuote(content, 1, content[0]) orelse return null) + 1;
    }
    while (i < content.len) : (i += 1) {
        if (content[i] != ':') continue;
        if (i + 1 == content.len) return i;
        if (content[i + 1] == ' ' or content[i + 1] == '\t') return i;
    }
    return null;
}

/// Index of the quote that closes a scalar opened at `start - 1`, honouring
/// YAML's escapes: `\"` inside a double-quoted scalar and `''` inside a
/// single-quoted one.
fn closingQuote(text: []const u8, start: usize, quote: u8) ?usize {
    var i = start;
    while (i < text.len) : (i += 1) {
        if (quote == '"' and text[i] == '\\') {
            i += 1;
            continue;
        }
        if (text[i] != quote) continue;
        if (quote == '\'' and i + 1 < text.len and text[i + 1] == '\'') {
            i += 1;
            continue;
        }
        return i;
    }
    return null;
}

/// Is `value` ONE quoted scalar -- a quote at each end and none in between?
///
/// The "none in between" is what separates `"Read, Grep"` (one quoted string
/// that happens to list two tools) from `'Read', 'Grep'` (two quoted items
/// whose first and last bytes are also quotes). Stripping the outer pair off
/// the latter would hand the splitter `Read', 'Grep` and leave a stray quote
/// on each item.
fn wholeQuotedScalar(value: []const u8) bool {
    if (value.len < 2) return false;
    const quote = value[0];
    if (quote != '"' and quote != '\'') return false;
    if (value[value.len - 1] != quote) return false;
    return std.mem.indexOfScalar(u8, value[1 .. value.len - 1], quote) == null;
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

test "bench-r15: getListValue reads a comma list written as one quoted scalar" {
    const allocator = testing.allocator;

    // A comma-separated value is a plain YAML string and may be written as a
    // quoted one. `getValue` unquoted the whole value before any splitting,
    // so this spelling has to keep working for the callers moving off it.
    const quoted = try getListValue(allocator, "tools: \"Read, Grep\"\n", "tools");
    defer freeList(allocator, quoted);
    try testing.expectEqual(@as(usize, 2), quoted.len);
    try testing.expectEqualStrings("Read", quoted[0]);
    try testing.expectEqualStrings("Grep", quoted[1]);

    // ...but a value that merely BEGINS and ENDS with a quote is two quoted
    // items, not one quoted scalar: stripping the outer pair would leave a
    // stray quote on each.
    const pair = try getListValue(allocator, "tools: 'Read', 'Grep'\n", "tools");
    defer freeList(allocator, pair);
    try testing.expectEqual(@as(usize, 2), pair.len);
    try testing.expectEqualStrings("Read", pair[0]);
    try testing.expectEqualStrings("Grep", pair[1]);

    // A single quoted item stays one item, with its quotes gone either way.
    const one = try getListValue(allocator, "tools: 'Read'\n", "tools");
    defer freeList(allocator, one);
    try testing.expectEqual(@as(usize, 1), one.len);
    try testing.expectEqualStrings("Read", one[0]);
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

test "isWellFormed accepts the frontmatter spellings the docs use" {
    // Block sequence, inline flow sequence, comma-separated scalar, comments,
    // a block scalar whose literal text contains colons, and a quoted scalar
    // that spans two lines: all parse, so none of them may be rejected.
    try testing.expect(isWellFormed("paths:\n  - \"src/**/*.ts\"\n  - docs/**\n"));
    try testing.expect(isWellFormed("paths: [\"src/**/*.ts\", 'docs/**']\n"));
    try testing.expect(isWellFormed("paths: src/**, docs/**\ndescription: a rule\n"));
    try testing.expect(isWellFormed("# leading comment\npaths:\n# inner comment\n- src/**\n"));
    try testing.expect(isWellFormed("description: |\n  key: not a mapping\n  paths: [also not\npaths: src/**\n"));
    try testing.expect(isWellFormed("description: \"opens here\n  and closes here\"\npaths: src/**\n"));
    try testing.expect(isWellFormed(""));
    // A plain scalar may legally contain flow indicators and apostrophes once
    // it has started with something else.
    try testing.expect(isWellFormed("description: see [1] and don't worry\npaths: src/**\n"));
    try testing.expect(isWellFormed("description: a stray ] is fine mid-scalar\n"));
    // A mapping nested inside a block sequence entry starts at the entry's
    // content column, which is legal even though it is deeper than the key.
    try testing.expect(isWellFormed("rules:\n  - name: one\n    paths: src/**\n  - name: two\n    paths: docs/**\n"));
}

test "isWellFormed rejects an unterminated flow sequence" {
    // The exact shape a lenient line scanner salvages a pattern out of: the
    // `[` never closes, so no YAML parser accepts the block at all.
    try testing.expect(!isWellFormed("paths: [\"src/**\"\n  bad: value\n"));
    try testing.expect(!isWellFormed("paths: [\"src/**\"\n"));
    try testing.expect(!isWellFormed("paths: {a: 1\n"));
    // Nesting is tracked, so an inner collection closing is not the outer one.
    try testing.expect(!isWellFormed("paths: [a, [b]\n  more: x\n"));
}

test "isWellFormed rejects an unterminated quoted scalar" {
    try testing.expect(!isWellFormed("description: \"never closed\npaths: src/**\n"));
    try testing.expect(!isWellFormed("description: 'never closed\n"));
}

test "isWellFormed rejects a mapping entry at an impossible indentation" {
    // "mapping values are not allowed in this context": `bad` is indented
    // under a key that already carried a scalar value.
    try testing.expect(!isWellFormed("paths: src/**\n  bad: value\n"));
    // A continuation line with no colon is a plain multi-line scalar, which
    // is legal -- only the mapping entry is an error.
    try testing.expect(isWellFormed("description: a value\n  continued here\n"));
}

test "isWellFormed rejects a duplicated key" {
    try testing.expect(!isWellFormed("paths: src/**\npaths: docs/**\n"));
    try testing.expect(!isWellFormed("a:\n  b: 1\n  b: 2\n"));
    // The same key under two different parents is not a duplicate.
    try testing.expect(isWellFormed("a:\n  b: 1\nc:\n  b: 2\n"));
}

test "isWellFormed rejects tab indentation" {
    try testing.expect(!isWellFormed("paths:\n\t- src/**\n"));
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
