//! MCP tool-name normalization to the canonical `mcp__<server>__<tool>` scheme.
//!
//! Ported from the reference project's `normalization.ts` and `mcpStringUtils.ts`.
//! Pure: no dependencies beyond std. Builders allocate; the parser returns
//! slices into its input (no allocation).
//!
//! Reference behavior:
//! - `normalizeNameForMCP(name)`: replace every char NOT in `[a-zA-Z0-9_-]` with
//!   `_`. For names starting with `"claude.ai "` additionally collapse runs of
//!   `_` to a single `_` and strip leading/trailing `_` (normalization.ts:17-23).
//! - `getMcpPrefix(server)` = `mcp__{normalize(server)}__` (mcpStringUtils.ts:19-25).
//! - `buildMcpToolName(server, tool)` = prefix + `normalize(tool)` (mcpStringUtils.ts:31-37).
//! - `mcpInfoFromString(s)` splits on `__`, requires first token `mcp` and a
//!   non-empty server, rejoins the remainder (preserving `__` in tool names) as
//!   the tool (mcpStringUtils.ts:43-52).

const std = @import("std");

const CLAUDE_AI_PREFIX = "claude.ai ";

/// Returns true if `c` is an allowed MCP name character: `[a-zA-Z0-9_-]`.
fn isAllowedMcpChar(c: u8) bool {
    return (c >= 'a' and c <= 'z') or
        (c >= 'A' and c <= 'Z') or
        (c >= '0' and c <= '9') or
        c == '_' or
        c == '-';
}

/// Normalize an MCP server/tool name: replace every char not in `[a-zA-Z0-9_-]`
/// with `_`. For names starting with `"claude.ai "` additionally collapse runs
/// of `_` to a single `_` and strip leading/trailing `_`.
///
/// Caller owns the returned slice.
pub fn normalizeNameForMCP(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    // First pass: char-by-char substitution.
    var replaced = try allocator.alloc(u8, name.len);
    errdefer allocator.free(replaced);
    for (name, 0..) |c, i| {
        replaced[i] = if (isAllowedMcpChar(c)) c else '_';
    }

    // The reference applies the collapse pass only when the ORIGINAL name starts
    // with the "claude.ai " literal prefix.
    if (!std.mem.startsWith(u8, name, CLAUDE_AI_PREFIX)) {
        return replaced;
    }

    // Second pass: collapse runs of `_` to a single `_`, then trim
    // leading/trailing `_`. Build into a fresh buffer and free the first.
    defer allocator.free(replaced);
    var collapsed = std.array_list.Managed(u8).init(allocator);
    errdefer collapsed.deinit();
    var prev_underscore = false;
    for (replaced) |c| {
        if (c == '_') {
            if (prev_underscore) continue;
            prev_underscore = true;
        } else {
            prev_underscore = false;
        }
        try collapsed.append(c);
    }
    var result = try collapsed.toOwnedSlice();
    // Trim leading/trailing `_`.
    const trimmed = std.mem.trim(u8, result, "_");
    if (trimmed.len == result.len) return result;
    // Shift the trimmed content to the front and resize.
    std.mem.copyForwards(u8, result[0..trimmed.len], trimmed);
    return allocator.realloc(result, trimmed.len);
}

/// Returns the MCP prefix for a server: `mcp__{normalize(server)}__`.
/// Caller owns the returned slice.
pub fn getMcpPrefix(allocator: std.mem.Allocator, server: []const u8) ![]u8 {
    const norm = try normalizeNameForMCP(allocator, server);
    defer allocator.free(norm);
    return std.fmt.allocPrint(allocator, "mcp__{s}__", .{norm});
}

/// Builds the canonical MCP tool name `mcp__{normalize(server)}__{normalize(tool)}`.
/// Caller owns the returned slice.
pub fn buildMcpToolName(allocator: std.mem.Allocator, server: []const u8, tool: []const u8) ![]u8 {
    const norm_server = try normalizeNameForMCP(allocator, server);
    defer allocator.free(norm_server);
    const norm_tool = try normalizeNameForMCP(allocator, tool);
    defer allocator.free(norm_tool);
    return std.fmt.allocPrint(allocator, "mcp__{s}__{s}", .{ norm_server, norm_tool });
}

/// Is `name` an MCP tool name, in the canonical `mcp__<server>__<tool>`
/// scheme or the legacy `mcp::<server>::<tool>` one dispatch still accepts?
///
/// bench-r9: the gates that decide whether a tool is a NETWORK call used to
/// test `startsWith(name, "mcp::")` on its own. Every name this module builds
/// is `mcp__`-prefixed, so those gates matched nothing and an MCP call went
/// through a `no-network` sandbox and an `allow_network = false` policy
/// unblocked -- a fail-OPEN direction. Both spellings belong in one predicate
/// so a gate cannot be written against only half of them again.
pub fn isMcpToolName(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "mcp__") or std.mem.startsWith(u8, name, "mcp::");
}

/// The names zcode keeps for its own built-in MCP servers. Documented under
/// MCP, "Configuration warnings": "Claude Code reserves the names of its
/// built-in servers, including `workspace`, `claude-in-chrome`,
/// `computer-use`, `Claude Preview`, and `Claude Browser`. If your
/// configuration defines a server with a reserved name, Claude Code skips it
/// at load time and shows a warning asking you to rename it. `claude mcp add`
/// rejects a reserved name with an error."
pub const reserved_server_names = [_][]const u8{
    "workspace",
    "claude-in-chrome",
    "computer-use",
    "Claude Preview",
    "Claude Browser",
};

/// Would a configured server called `name` take a built-in server's name?
///
/// This is a fail-closed check, and it runs over the NORMALIZED form of both
/// sides, case-insensitively, because the model-facing identity of a server
/// is its normalized name: `getMcpPrefix` turns `Claude Preview`,
/// `Claude_Preview` and `claude preview` all into `mcp__Claude_Preview__`.
/// Comparing the raw strings would let any of the other spellings load and
/// put two different servers behind one set of tool names -- a configuration
/// in the repository could then shadow a built-in server's tools. Allocation
/// free, so the config loader can call it on every entry it reads.
pub fn isReservedServerName(name: []const u8) bool {
    for (reserved_server_names) |reserved| {
        if (eqlNormalizedIgnoreCase(name, reserved)) return true;
    }
    return false;
}

/// Do `a` and `b` normalize (per `normalizeNameForMCP`'s character pass) to
/// the same name, ignoring ASCII case? The character pass is length
/// preserving, so this needs no buffer.
fn eqlNormalizedIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        const na = if (isAllowedMcpChar(ca)) std.ascii.toLower(ca) else '_';
        const nb = if (isAllowedMcpChar(cb)) std.ascii.toLower(cb) else '_';
        if (na != nb) return false;
    }
    return true;
}

/// How many leading bytes of `candidate` the NORMALIZED form of `raw`
/// occupies, or null when `candidate` does not start with it.
///
/// `buildMcpToolName` is a one-way transform -- `.` and ` ` both become `_`,
/// and a name may already contain `__` -- so a canonical `mcp__a__b` name
/// cannot be split back into its parts by looking for separators. The only
/// sound direction is forward: take a name you already have (a configured
/// server, a tool a server advertised), normalize it, and ask whether the
/// canonical name starts with it. This is that question, without the
/// allocation `normalizeNameForMCP` would cost, so a resolver can ask it once
/// per configured server on a dispatch or permission path.
///
/// The character pass is length preserving, which is the whole of the common
/// case. Only the `claude.ai ` collapse-and-trim pass changes the length, and
/// that arm streams the collapse instead of materializing it. Trailing
/// underscores are held back rather than emitted, exactly as the trim drops
/// them.
pub fn normalizedPrefixLen(raw: []const u8, candidate: []const u8) ?usize {
    if (!std.mem.startsWith(u8, raw, CLAUDE_AI_PREFIX)) {
        if (candidate.len < raw.len) return null;
        for (raw, candidate[0..raw.len]) |cr, cc| {
            const n: u8 = if (isAllowedMcpChar(cr)) cr else '_';
            if (n != cc) return null;
        }
        return raw.len;
    }
    var taken: usize = 0;
    var prev_underscore = false;
    var pending_underscore = false;
    var seen_kept = false;
    for (raw) |cr| {
        const n: u8 = if (isAllowedMcpChar(cr)) cr else '_';
        if (n == '_') {
            // Collapse a run to one, and hold it back: a leading run is
            // trimmed away, and a trailing one must be too, which is only
            // knowable once a non-underscore follows.
            if (prev_underscore) continue;
            prev_underscore = true;
            if (seen_kept) pending_underscore = true;
            continue;
        }
        prev_underscore = false;
        if (pending_underscore) {
            if (taken >= candidate.len or candidate[taken] != '_') return null;
            taken += 1;
            pending_underscore = false;
        }
        seen_kept = true;
        if (taken >= candidate.len or candidate[taken] != n) return null;
        taken += 1;
    }
    return taken;
}

/// Does `raw` normalize to exactly `candidate`? The equality companion of
/// `normalizedPrefixLen`, and the comparison a resolver uses to recognise the
/// tool half of a canonical name among the names a server advertised.
pub fn normalizedEquals(raw: []const u8, candidate: []const u8) bool {
    const taken = normalizedPrefixLen(raw, candidate) orelse return false;
    return taken == candidate.len;
}

/// Does the canonical name `name` address `server`'s tool namespace -- i.e.
/// is it `mcp__<normalize(server)>__…`? Returns the TOOL segment (the bytes
/// after the server's own `__`), or null when it addresses another server.
/// An empty tool segment is null too: `mcp__server__` names no tool.
pub fn toolSegmentForServer(name: []const u8, server: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, name, "mcp__")) return null;
    const rest = name["mcp__".len..];
    const seg = normalizedPrefixLen(server, rest) orelse return null;
    if (seg == 0) return null;
    if (!std.mem.startsWith(u8, rest[seg..], "__")) return null;
    const tool = rest[seg + 2 ..];
    return if (tool.len == 0) null else tool;
}

pub const McpInfo = struct {
    /// Slice into the input name.
    server: []const u8,
    /// Slice into the input name; null when the name is just `mcp__server`
    /// (no tool component). Non-null tools may themselves contain `__` because
    /// the reference rejoins all trailing tokens.
    tool: ?[]const u8,
};

/// Parses a canonical `mcp__server__tool` name back into its parts. Splits on
/// `__`, requires the first token to be exactly `mcp` and a non-empty server.
/// The remaining tokens are rejoined with `__` for the tool (preserving the
/// reference's double-underscore-in-tool behavior). Returns slices into `name`;
/// no allocation. Returns null for non-MCP names.
pub fn mcpInfoFromString(name: []const u8) ?McpInfo {
    if (!std.mem.startsWith(u8, name, "mcp__")) return null;
    // After the literal "mcp__" prefix, the next token is the server. The
    // server ends at the next "__"; everything after that is the tool (which
    // may itself contain "__").
    const rest = name["mcp__".len..];
    const sep = std.mem.indexOf(u8, rest, "__");
    if (sep) |s| {
        const server = rest[0..s];
        if (server.len == 0) return null;
        const tool = rest[s + 2 ..];
        return .{ .server = server, .tool = if (tool.len == 0) null else tool };
    }
    // No further "__": the whole remainder is the server, no tool.
    if (rest.len == 0) return null;
    return .{ .server = rest, .tool = null };
}

const testing = std.testing;

test "normalizeNameForMCP replaces disallowed chars with underscore" {
    const out = try normalizeNameForMCP(testing.allocator, "git hub.io");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("git_hub_io", out);
}

test "normalizeNameForMCP keeps allowed chars" {
    const out = try normalizeNameForMCP(testing.allocator, "create_issue-v2");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("create_issue-v2", out);
}

test "normalizeNameForMCP collapses underscores for claude.ai prefix" {
    const out = try normalizeNameForMCP(testing.allocator, "claude.ai My Server");
    defer testing.allocator.free(out);
    // "claude.ai My Server" -> char pass -> "claude_ai_My_Server" (the ".ai " run
    // becomes "_ai_"), then collapse runs and trim -> no doubled `_`, no
    // leading/trailing `_`.
    try testing.expectEqualStrings("claude_ai_My_Server", out);
}

test "normalizeNameForMCP collapses and trims edges for claude.ai prefix" {
    // Trailing/leading disallowed chars become `_`, then trimmed.
    const out = try normalizeNameForMCP(testing.allocator, "claude.ai  Foo!!  ");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("claude_ai_Foo", out);
}

test "buildMcpToolName produces canonical name" {
    const out = try buildMcpToolName(testing.allocator, "github", "create issue");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("mcp__github__create_issue", out);
}

test "getMcpPrefix produces mcp__server__" {
    const out = try getMcpPrefix(testing.allocator, "github");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("mcp__github__", out);
}

test "mcpInfoFromString splits server and tool" {
    const info = mcpInfoFromString("mcp__github__create_issue").?;
    try testing.expectEqualStrings("github", info.server);
    try testing.expectEqualStrings("create_issue", info.tool.?);
}

test "mcpInfoFromString rejoins double-underscore tool (known limitation)" {
    const info = mcpInfoFromString("mcp__my__server__tool").?;
    try testing.expectEqualStrings("my", info.server);
    try testing.expectEqualStrings("server__tool", info.tool.?);
}

test "mcpInfoFromString rejects non-mcp names" {
    try testing.expect(mcpInfoFromString("Write") == null);
    try testing.expect(mcpInfoFromString("mcp__") == null);
}

test "bench-r9: isMcpToolName covers the canonical and legacy spellings" {
    try testing.expect(isMcpToolName("mcp__github__create_issue"));
    try testing.expect(isMcpToolName("mcp__bench__echo"));
    try testing.expect(isMcpToolName("mcp::demo::echo"));
    try testing.expect(!isMcpToolName("mcp_invoke"));
    try testing.expect(!isMcpToolName("Bash"));
    try testing.expect(!isMcpToolName(""));
}

test "isReservedServerName covers every built-in name" {
    for (reserved_server_names) |name| try testing.expect(isReservedServerName(name));
    try testing.expect(isReservedServerName("workspace"));
    try testing.expect(isReservedServerName("claude-in-chrome"));
    try testing.expect(isReservedServerName("computer-use"));
}

test "isReservedServerName catches a spelling that normalizes onto a built-in prefix" {
    // All three build the same `mcp__Claude_Preview__` tool prefix, so all
    // three would shadow the built-in server.
    try testing.expect(isReservedServerName("Claude Preview"));
    try testing.expect(isReservedServerName("Claude_Preview"));
    try testing.expect(isReservedServerName("claude preview"));
    try testing.expect(isReservedServerName("WORKSPACE"));
}

test "isReservedServerName leaves an ordinary name alone" {
    try testing.expect(!isReservedServerName("bench"));
    try testing.expect(!isReservedServerName("workspaces"));
    try testing.expect(!isReservedServerName("my-workspace"));
    try testing.expect(!isReservedServerName("claude_in_chrome"));
    try testing.expect(!isReservedServerName(""));
}

test "bench-r16: normalizedEquals recognises the rewrites the canonical scheme makes" {
    try testing.expect(normalizedEquals("my.server", "my_server"));
    try testing.expect(normalizedEquals("my server", "my_server"));
    try testing.expect(normalizedEquals("reports__v2", "reports__v2"));
    try testing.expect(normalizedEquals("write_probe", "write_probe"));
    // Not a match: the normalized form has to be the WHOLE candidate.
    try testing.expect(!normalizedEquals("reports__v2", "reports"));
    try testing.expect(!normalizedEquals("reports", "reports__v2"));
    try testing.expect(!normalizedEquals("my.server", "my.server"));
}

test "bench-r16: normalizedEquals follows the claude.ai collapse-and-trim pass" {
    // `normalizeNameForMCP` is the definition; this must agree with it for
    // every name, or a resolver would miss the server that built the name.
    const names = [_][]const u8{
        "claude.ai My Server",
        "claude.ai  Foo!!  ",
        "claude.ai ",
        "claude.ai x",
        "my.server",
        "reports__v2",
        "a_b__c",
        " leading",
        "trailing ",
    };
    for (names) |name| {
        const norm = try normalizeNameForMCP(testing.allocator, name);
        defer testing.allocator.free(norm);
        try testing.expect(normalizedEquals(name, norm));
        try testing.expectEqual(@as(?usize, norm.len), normalizedPrefixLen(name, norm));
    }
}

test "bench-r16: toolSegmentForServer asks the server instead of splitting the name" {
    // The split-at-the-first-`__` inversion loses the tail of a `__` server
    // name and cannot undo the `.`->`_` rewrite at all. Asking a candidate
    // server does both.
    try testing.expectEqualStrings(
        "write_probe",
        toolSegmentForServer("mcp__reports__v2__write_probe", "reports__v2").?,
    );
    try testing.expectEqualStrings(
        "write_probe",
        toolSegmentForServer("mcp__my_server__write_probe", "my.server").?,
    );
    try testing.expectEqualStrings(
        "v2__write_probe",
        toolSegmentForServer("mcp__reports__v2__write_probe", "reports").?,
    );
    // A different server's namespace, a prefix that stops mid-segment, and a
    // name with no tool part all answer null.
    try testing.expect(toolSegmentForServer("mcp__reports__v2__write_probe", "other") == null);
    try testing.expect(toolSegmentForServer("mcp__reports__v2__write_probe", "report") == null);
    try testing.expect(toolSegmentForServer("mcp__reports__v2", "reports__v2") == null);
    try testing.expect(toolSegmentForServer("Write", "reports") == null);
}

test "mcpInfoFromString server only yields null tool" {
    const info = mcpInfoFromString("mcp__github").?;
    try testing.expectEqualStrings("github", info.server);
    try testing.expect(info.tool == null);
}
