//! Recognise an MCP prompt invoked as a slash command.
//!
//! "Claude Code lists each MCP prompt as `/servername:promptname (MCP)`.
//! Typing `/mcp__servername__promptname` also runs it." Arguments are "passed
//! space-separated after the command", and "Claude Code splits the arguments
//! on whitespace, so each argument is a single token". The prompt's result is
//! then "injected directly into the conversation" -- so what the model
//! receives is the server's prompt text, never the `/mcp__...` line.
//!
//! Both halves are pure: parsing the command line here, and binding the
//! tokens to the prompt's declared argument names. The RPCs live in the
//! caller.

const std = @import("std");
const mcp_name = @import("mcp_name.zig");
const std_io = @import("std_io.zig");

/// A parsed `/mcp__<server>__<prompt> [args...]` invocation. All slices
/// borrow from the input line.
pub const Invocation = struct {
    server: []const u8,
    prompt: []const u8,
    /// The raw argument text after the command, already trimmed. Split into
    /// tokens with `argTokens`.
    args: []const u8,
};

/// Parse `line` as an MCP prompt slash command, or null when it is not one.
///
/// Accepted shapes, matching what the docs say is typed:
///   `/mcp__server__prompt`
///   `/mcp__server__prompt arg1 arg2`
/// A line with anything before the leading `/`, or a name that is not the
/// `mcp__<server>__<tool>` form, is not an invocation -- an ordinary prompt
/// that merely mentions one must stay an ordinary prompt.
pub fn parse(line: []const u8) ?Invocation {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    if (trimmed.len < 2 or trimmed[0] != '/') return null;
    const body = trimmed[1..];

    // The command name ends at the first whitespace; everything after it is
    // the argument text.
    const name_end = std.mem.indexOfAny(u8, body, " \t\r\n") orelse body.len;
    const name = body[0..name_end];
    const args = std.mem.trim(u8, body[name_end..], " \t\r\n");

    const info = mcp_name.mcpInfoFromString(name) orelse return null;
    const prompt = info.tool orelse return null;
    if (info.server.len == 0 or prompt.len == 0) return null;
    return .{ .server = info.server, .prompt = prompt, .args = args };
}

/// Iterate the whitespace-separated argument tokens of an invocation.
pub fn argTokens(args: []const u8) std.mem.TokenIterator(u8, .any) {
    return std.mem.tokenizeAny(u8, args, " \t\r\n");
}

/// Bind the whitespace-split argument tokens to `names` positionally and
/// render the `prompts/get` `arguments` object. A name with no token left is
/// omitted (the server applies its own default); a token past the last
/// declared name is dropped, because there is no argument for it to be.
///
/// Returns "{}" when nothing binds, which is a valid empty argument object.
/// Caller owns the result.
pub fn buildArgumentsJson(
    allocator: std.mem.Allocator,
    names: []const []const u8,
    args: []const u8,
) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();
    try out.append('{');
    var it = argTokens(args);
    var wrote: usize = 0;
    for (names) |name| {
        const token = it.next() orelse break;
        if (wrote > 0) try out.append(',');
        try out.writer().print("{f}:{f}", .{ std.json.fmt(name, .{}), std.json.fmt(token, .{}) });
        wrote += 1;
    }
    try out.append('}');
    return out.toOwnedSlice();
}

const testing = std.testing;

test "mcp prompt command: a /mcp__server__prompt line parses with its arguments" {
    const inv = parse("/mcp__bench__greet benchmark").?;
    try testing.expectEqualStrings("bench", inv.server);
    try testing.expectEqualStrings("greet", inv.prompt);
    try testing.expectEqualStrings("benchmark", inv.args);
}

test "mcp prompt command: no arguments is still an invocation" {
    const inv = parse("/mcp__github__list_prs").?;
    try testing.expectEqualStrings("github", inv.server);
    try testing.expectEqualStrings("list_prs", inv.prompt);
    try testing.expectEqualStrings("", inv.args);
}

test "mcp prompt command: several arguments stay separate tokens" {
    const inv = parse("  /mcp__jira__create_issue login-bug high  ").?;
    try testing.expectEqualStrings("jira", inv.server);
    try testing.expectEqualStrings("create_issue", inv.prompt);
    var it = argTokens(inv.args);
    try testing.expectEqualStrings("login-bug", it.next().?);
    try testing.expectEqualStrings("high", it.next().?);
    try testing.expect(it.next() == null);
}

test "mcp prompt command: an ordinary prompt is not an invocation" {
    try testing.expect(parse("Say hello.") == null);
    try testing.expect(parse("run /mcp__bench__greet for me") == null);
    try testing.expect(parse("/help") == null);
    try testing.expect(parse("/mcp__bench") == null);
    try testing.expect(parse("") == null);
    try testing.expect(parse("/") == null);
}

test "mcp prompt command: tokens bind to declared argument names in order" {
    const names = [_][]const u8{ "who", "mood" };
    const json = try buildArgumentsJson(testing.allocator, &names, "benchmark cheerful");
    defer testing.allocator.free(json);
    try testing.expectEqualStrings("{\"who\":\"benchmark\",\"mood\":\"cheerful\"}", json);
}

test "mcp prompt command: a missing or extra token is handled without inventing one" {
    const names = [_][]const u8{ "who", "mood" };
    const fewer = try buildArgumentsJson(testing.allocator, &names, "benchmark");
    defer testing.allocator.free(fewer);
    try testing.expectEqualStrings("{\"who\":\"benchmark\"}", fewer);

    const none = try buildArgumentsJson(testing.allocator, &names, "");
    defer testing.allocator.free(none);
    try testing.expectEqualStrings("{}", none);

    const one_name = [_][]const u8{"who"};
    const extra = try buildArgumentsJson(testing.allocator, &one_name, "benchmark ignored");
    defer testing.allocator.free(extra);
    try testing.expectEqualStrings("{\"who\":\"benchmark\"}", extra);
}

test "mcp prompt command: a token needing JSON escaping is escaped" {
    const names = [_][]const u8{"who"};
    const json = try buildArgumentsJson(testing.allocator, &names, "\"quoted\"");
    defer testing.allocator.free(json);
    try testing.expectEqualStrings("{\"who\":\"\\\"quoted\\\"\"}", json);
}
