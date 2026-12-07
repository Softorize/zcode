//! Persisting a "Yes, and don't ask again" permission answer.
//!
//! The public permissions documentation splits an always-approve answer in
//! two by tool type, and the split is the whole contract this module exists
//! for:
//!
//!   * a **Bash command**'s (and a WebFetch domain's) approval saves
//!     "Permanently per repository and command", and "Claude Code saves the
//!     rule to `.claude/settings.local.json` at the root of the git
//!     repository";
//!   * a **file modification**'s approval "isn't saved to the file: ... it
//!     lasts until the session ends".
//!
//! So the session-scoped grant that `agent_tools` already keeps is the right
//! and complete answer for Edit/Write, and the wrong half of the answer for
//! Bash. `persistsAcrossSessions` is where that decision lives, as a pure
//! function over the tool name, and `record` is the write.
//!
//! Everything here is **best effort on failure**: a rule that cannot be
//! written must not fail the tool call the user just approved. The grant is
//! already in force for this session either way, so a failed write costs the
//! user a second prompt in a later session and nothing more. It is never
//! fail-OPEN in the other direction: nothing here widens a permission, it
//! only records one the user granted at an interactive prompt.

const std = @import("std");
const rt = @import("zcode_runtime");
const std_io = @import("std_io.zig");
const parse_helpers = @import("parse_helpers.zig");
const command_prefix = @import("command_prefix.zig");
// `arg_parse` directly rather than `tools/registry.zig`, which re-exports the
// same `getArg`: the registry pulls in the tool implementations, and this
// module is reached FROM the tool dispatch path.
const arg_parse = @import("../tools/arg_parse.zig");

/// Does an always-approve answer for `tool_name` outlive the session?
///
/// True only for the tool types the docs put in the "Permanently per
/// repository and ..." rows. Everything else -- Edit, Write, MultiEdit,
/// NotebookEdit, MCP tools, the Task tool -- is session-scoped, which is
/// what the caller's in-memory grant already provides.
pub fn persistsAcrossSessions(tool_name: []const u8) bool {
    const permanent = [_][]const u8{
        "Bash",       "bash",      "shell",
        "WebFetch",   "web_fetch", "WebSearch",
        "web_search",
    };
    for (permanent) |n| if (std.mem.eql(u8, tool_name, n)) return true;
    return false;
}

/// The rule text to save for an approved call, or null when none can be
/// derived. Caller owns the result.
///
/// For Bash this is the documented command-prefix form, `Bash(<prefix>)`,
/// using the same `command_prefix.extract` heuristic that already builds the
/// prompt's own "Suggested allow-rules:" line -- so the rule that gets saved
/// is the rule the dialog named, which is the promise the docs make ("a rule
/// you save from a prompt covers only what its option named"). For WebFetch
/// it is the `domain:<host>` form.
///
/// When no prefix can be derived the fallback is the **exact command**, not a
/// bare `Bash` rule. `command_prefix.extract` deliberately refuses to turn a
/// bare shell into a prefix -- `Bash(sh)` would allow every shell invocation
/// there is -- and that refusal is right, but it is not a reason to save
/// nothing: a rule naming the whole command allows exactly the call the user
/// approved and strictly less than any prefix would, so it is the narrowest
/// rule available rather than a widening. A bare `Bash` rule is never
/// written, because that would grant far more than the option named, which
/// is the widening the docs forbid.
pub fn ruleFor(
    allocator: std.mem.Allocator,
    tool_name: []const u8,
    args: []const u8,
) !?[]u8 {
    if (!persistsAcrossSessions(tool_name)) return null;

    if (std.mem.eql(u8, tool_name, "WebSearch") or std.mem.eql(u8, tool_name, "web_search")) {
        // The docs' row for web search is "Permanently per repository" with
        // no finer scope, so the tool name alone IS what the option named.
        return try allocator.dupe(u8, "WebSearch");
    }

    if (std.mem.eql(u8, tool_name, "WebFetch") or std.mem.eql(u8, tool_name, "web_fetch")) {
        const url = arg_parse.getArg(args, "url") orelse return null;
        const host = hostOf(url) orelse return null;
        if (host.len == 0) return null;
        return try std.fmt.allocPrint(allocator, "WebFetch(domain:{s})", .{host});
    }

    const command = arg_parse.getArg(args, "command") orelse return null;
    if (command_prefix.extract(allocator, command) catch null) |prefix| {
        defer allocator.free(prefix);
        if (prefix.len > 0) return try std.fmt.allocPrint(allocator, "Bash({s})", .{prefix});
    }
    const exact = std.mem.trim(u8, command, " \t\r\n");
    if (!isRuleSafeCommand(exact)) return null;
    return try std.fmt.allocPrint(allocator, "Bash({s})", .{exact});
}

/// May `command` be embedded in a `Bash(...)` rule verbatim?
///
/// Fails closed. A `)` would terminate the rule early and leave the tail
/// outside it, and a newline would split one rule into two -- either way the
/// rule the user is shown is not the rule that gets stored, which is the one
/// thing a permission rule may never do. `:` is refused at the end because
/// `Tool(x:*)` is the documented PREFIX form: storing a command that happens
/// to end in `:*` as an "exact" rule would silently widen it to a prefix.
fn isRuleSafeCommand(command: []const u8) bool {
    if (command.len == 0 or command.len > 512) return false;
    if (std.mem.endsWith(u8, command, ":*")) return false;
    for (command) |c| {
        if (c == ')' or c == '(' or c == '\n' or c == '\r') return false;
        // No control characters: a rule a user cannot read in `/permissions`
        // is a rule they cannot audit.
        if (c < 0x20) return false;
    }
    return true;
}

/// The host of an `http(s)://[user:pw@]host[:port]/...` URL, borrowed from
/// `url`.
///
/// Userinfo is stripped **before** the host is scanned, not after. Doing it
/// the other way round is wrong and was: the scan stops at the first `:`,
/// which in `https://user:pw@example.org/` is the one inside the credentials,
/// so the "host" came out as `user` and the `@` was never seen -- a rule
/// naming a domain that does not exist, built out of someone's username.
fn hostOf(url: []const u8) ?[]const u8 {
    const after_scheme = blk: {
        const marker = "://";
        const idx = std.mem.indexOf(u8, url, marker) orelse break :blk url;
        break :blk url[idx + marker.len ..];
    };

    // The authority ends at the first `/`, `?` or `#`; userinfo is whatever
    // precedes an `@` INSIDE it, so an `@` later in a path cannot be mistaken
    // for a credential separator.
    var authority_end = after_scheme.len;
    for (after_scheme, 0..) |c, i| {
        if (c == '/' or c == '?' or c == '#') {
            authority_end = i;
            break;
        }
    }
    var authority = after_scheme[0..authority_end];
    if (std.mem.lastIndexOfScalar(u8, authority, '@')) |at| {
        authority = authority[at + 1 ..];
    }

    // What is left is `host[:port]`.
    var end = authority.len;
    for (authority, 0..) |c, i| {
        if (c == ':') {
            end = i;
            break;
        }
    }
    return authority[0..end];
}

/// Record an always-approve answer for `tool_name`/`args` in
/// `<repo_root>/.claude/settings.local.json`. A no-op for a tool whose
/// approval is session-scoped, and a no-op when no rule can be derived.
///
/// Best effort: returns without error on any filesystem or parse problem.
pub fn record(
    allocator: std.mem.Allocator,
    repo_root: []const u8,
    tool_name: []const u8,
    args: []const u8,
) void {
    if (repo_root.len == 0) return;
    const rule = (ruleFor(allocator, tool_name, args) catch null) orelse return;
    defer allocator.free(rule);

    const path = std.fs.path.join(allocator, &.{ repo_root, ".claude", "settings.local.json" }) catch return;
    defer allocator.free(path);

    appendAllowRule(allocator, path, rule) catch return;
}

/// Read-modify-write `permissions.allow` in `settings_path`, appending
/// `rule` unless it is already there.
///
/// Every other field, top-level or under `permissions` -- `deny`, `ask`,
/// `defaultMode`, `hooks`, `env` -- is copied forward as the same JSON node
/// and re-serialized, so this never edits a key it was not asked about. That
/// is a hard guardrail and not an optimisation: this function runs because
/// the user approved ONE action, and a read-modify-write that dropped a
/// `deny` rule would turn an approval into a privilege escalation.
pub fn appendAllowRule(
    allocator: std.mem.Allocator,
    settings_path: []const u8,
    rule: []const u8,
) !void {
    if (std.fs.path.dirname(settings_path)) |dir| {
        if (dir.len > 0) std.Io.Dir.cwd().createDirPath(rt.io, dir) catch {};
    }

    const existing = std.Io.Dir.cwd().readFileAlloc(rt.io, settings_path, allocator, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => try allocator.dupe(u8, ""),
        else => return err,
    };
    defer allocator.free(existing);

    var parsed: ?std.json.Parsed(std.json.Value) = null;
    defer if (parsed) |*p| p.deinit();
    if (existing.len > 0) {
        if (parse_helpers.parseJsonBounded(std.json.Value, allocator, parse_helpers.stripBom(existing))) |p| {
            parsed = p;
        } else |_| {}
    }

    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const sa = scratch.allocator();

    var allow_list = std.json.Array.init(sa);
    var perm_map: std.json.ObjectMap = .empty;

    if (parsed) |p| {
        if (p.value == .object) {
            if (p.value.object.get("permissions")) |perm_val| {
                if (perm_val == .object) {
                    var it = perm_val.object.iterator();
                    while (it.next()) |kv| {
                        if (std.mem.eql(u8, kv.key_ptr.*, "allow")) {
                            if (kv.value_ptr.* == .array) {
                                for (kv.value_ptr.*.array.items) |item| {
                                    // Already granted: nothing to do, and
                                    // appending would grow the file on every
                                    // approval of the same command.
                                    if (item == .string and std.mem.eql(u8, item.string, rule)) return;
                                    try allow_list.append(item);
                                }
                            }
                            continue;
                        }
                        try perm_map.put(sa, kv.key_ptr.*, kv.value_ptr.*);
                    }
                }
            }
        }
    }
    try allow_list.append(.{ .string = try sa.dupe(u8, rule) });
    try perm_map.put(sa, "allow", .{ .array = allow_list });

    var root_map: std.json.ObjectMap = .empty;
    if (parsed) |p| {
        if (p.value == .object) {
            var it = p.value.object.iterator();
            while (it.next()) |kv| {
                if (std.mem.eql(u8, kv.key_ptr.*, "permissions")) continue;
                try root_map.put(sa, kv.key_ptr.*, kv.value_ptr.*);
            }
        }
    }
    try root_map.put(sa, "permissions", .{ .object = perm_map });

    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    try std.json.Stringify.value(std.json.Value{ .object = root_map }, .{ .whitespace = .indent_2 }, out.writer());
    try out.writer().writeByte('\n');

    try writeFileAtomic(allocator, settings_path, out.items());
}

fn writeFileAtomic(allocator: std.mem.Allocator, target: []const u8, bytes: []const u8) !void {
    const tmp_path = try std.fmt.allocPrint(allocator, "{s}.tmp", .{target});
    defer allocator.free(tmp_path);
    errdefer std.Io.Dir.cwd().deleteFile(rt.io, tmp_path) catch {};

    {
        const file = try std.Io.Dir.cwd().createFile(rt.io, tmp_path, .{
            .truncate = true,
            .permissions = std.Io.File.Permissions.fromMode(0o600),
        });
        defer file.close(rt.io);
        try file.writeStreamingAll(rt.io, bytes);
        file.sync(rt.io) catch {};
    }

    try std.Io.Dir.renameAbsolute(tmp_path, target, rt.io);
}

// ── tests ──

const testing = std.testing;

test "persistsAcrossSessions matches the documented permanent rows only" {
    try testing.expect(persistsAcrossSessions("Bash"));
    try testing.expect(persistsAcrossSessions("WebFetch"));
    try testing.expect(persistsAcrossSessions("WebSearch"));
    // A file modification's approval "lasts until the session ends".
    try testing.expect(!persistsAcrossSessions("Write"));
    try testing.expect(!persistsAcrossSessions("Edit"));
    try testing.expect(!persistsAcrossSessions("MultiEdit"));
    try testing.expect(!persistsAcrossSessions("NotebookEdit"));
    try testing.expect(!persistsAcrossSessions("Read"));
    try testing.expect(!persistsAcrossSessions("Task"));
}

test "ruleFor derives the documented Bash command-prefix form" {
    const rule = (try ruleFor(testing.allocator, "Bash", "command=npm run build")).?;
    defer testing.allocator.free(rule);
    try testing.expect(std.mem.startsWith(u8, rule, "Bash("));
    try testing.expect(std.mem.endsWith(u8, rule, ")"));
    // The prefix names the command, not the whole invocation.
    try testing.expect(std.mem.indexOf(u8, rule, "npm") != null);
}

test "ruleFor derives the domain form for a web fetch and strips credentials" {
    const rule = (try ruleFor(testing.allocator, "WebFetch", "url=https://docs.example.com/a/b?q=1")).?;
    defer testing.allocator.free(rule);
    try testing.expectEqualStrings("WebFetch(domain:docs.example.com)", rule);

    const creds = (try ruleFor(testing.allocator, "WebFetch", "url=https://user:pw@hidden.example.org/x")).?;
    defer testing.allocator.free(creds);
    try testing.expectEqualStrings("WebFetch(domain:hidden.example.org)", creds);
}

test "ruleFor declines a session-scoped tool and a Bash call with no command" {
    try testing.expect((try ruleFor(testing.allocator, "Write", "file_path=a.txt")) == null);
    try testing.expect((try ruleFor(testing.allocator, "Bash", "description=no command here")) == null);
}

test "appendAllowRule creates the file and the permissions.allow array" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(dir);

    const path = try std.fs.path.join(testing.allocator, &.{ dir, ".claude", "settings.local.json" });
    defer testing.allocator.free(path);

    try appendAllowRule(testing.allocator, path, "Bash(npm run)");

    const body = try std.Io.Dir.cwd().readFileAlloc(rt.io, path, testing.allocator, .limited(64 * 1024));
    defer testing.allocator.free(body);
    try testing.expect(std.mem.indexOf(u8, body, "Bash(npm run)") != null);
    try testing.expect(std.mem.indexOf(u8, body, "permissions") != null);
    try testing.expect(std.mem.indexOf(u8, body, "allow") != null);
}

test "appendAllowRule keeps every other field, deny rules included" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(dir);

    try tmp.dir.createDirPath(rt.io, ".claude");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".claude/settings.local.json",
        .data =
        \\{"env":{"KEEP":"me"},
        \\ "permissions":{"allow":["Bash(git status)"],
        \\                "deny":["Bash(curl:*)"],
        \\                "defaultMode":"plan"}}
        ,
    });

    const path = try std.fs.path.join(testing.allocator, &.{ dir, ".claude", "settings.local.json" });
    defer testing.allocator.free(path);

    try appendAllowRule(testing.allocator, path, "Bash(npm run)");

    const body = try std.Io.Dir.cwd().readFileAlloc(rt.io, path, testing.allocator, .limited(64 * 1024));
    defer testing.allocator.free(body);
    // The new rule is there...
    try testing.expect(std.mem.indexOf(u8, body, "Bash(npm run)") != null);
    // ...and nothing else was dropped. The deny rule is the one that matters:
    // losing it would turn one approval into a privilege escalation.
    try testing.expect(std.mem.indexOf(u8, body, "Bash(curl:*)") != null);
    try testing.expect(std.mem.indexOf(u8, body, "Bash(git status)") != null);
    try testing.expect(std.mem.indexOf(u8, body, "defaultMode") != null);
    try testing.expect(std.mem.indexOf(u8, body, "KEEP") != null);
}

test "appendAllowRule is idempotent for a rule already granted" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(dir);

    const path = try std.fs.path.join(testing.allocator, &.{ dir, ".claude", "settings.local.json" });
    defer testing.allocator.free(path);

    try appendAllowRule(testing.allocator, path, "Bash(npm run)");
    try appendAllowRule(testing.allocator, path, "Bash(npm run)");

    const body = try std.Io.Dir.cwd().readFileAlloc(rt.io, path, testing.allocator, .limited(64 * 1024));
    defer testing.allocator.free(body);
    const first = std.mem.indexOf(u8, body, "Bash(npm run)").?;
    try testing.expect(std.mem.indexOf(u8, body[first + 1 ..], "Bash(npm run)") == null);
}

test "record is a no-op for a session-scoped tool and writes nothing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(dir);

    record(testing.allocator, dir, "Write", "file_path=a.txt");

    const path = try std.fs.path.join(testing.allocator, &.{ dir, ".claude", "settings.local.json" });
    defer testing.allocator.free(path);
    try testing.expect(std.Io.Dir.cwd().readFileAlloc(rt.io, path, testing.allocator, .limited(1024)) == error.FileNotFound);
}

test "record writes the rule for an approved Bash command" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(dir);

    record(testing.allocator, dir, "Bash", "command=npm run build");

    const path = try std.fs.path.join(testing.allocator, &.{ dir, ".claude", "settings.local.json" });
    defer testing.allocator.free(path);
    const body = try std.Io.Dir.cwd().readFileAlloc(rt.io, path, testing.allocator, .limited(64 * 1024));
    defer testing.allocator.free(body);
    try testing.expect(std.mem.indexOf(u8, body, "npm") != null);
}

test "record on an empty repo root does nothing rather than writing to the cwd" {
    // Defensive: a caller with no resolved workspace must not create a
    // `.claude/settings.local.json` relative to wherever the process happens
    // to be running.
    record(testing.allocator, "", "Bash", "command=npm run build");
}

test "ruleFor falls back to the exact command when no safe prefix exists" {
    // `command_prefix.extract` refuses to turn a bare shell into a prefix,
    // because `Bash(sh)` would allow every shell invocation there is. That
    // refusal is right, but saving nothing is not the answer: a rule naming
    // the whole command allows exactly the call that was approved.
    const rule = (try ruleFor(testing.allocator, "Bash", "command=sh ./deploy.sh")).?;
    defer testing.allocator.free(rule);
    try testing.expectEqualStrings("Bash(sh ./deploy.sh)", rule);
}

test "ruleFor never writes a bare tool rule, however unbounded the command" {
    const rule = (try ruleFor(testing.allocator, "Bash", "command=bash -lc make-all")).?;
    defer testing.allocator.free(rule);
    try testing.expect(!std.mem.eql(u8, rule, "Bash"));
    try testing.expect(!std.mem.eql(u8, rule, "Bash(bash)"));
    try testing.expect(!std.mem.eql(u8, rule, "Bash(sh)"));
}

test "isRuleSafeCommand fails closed on anything that could change the rule's meaning" {
    try testing.expect(isRuleSafeCommand("npm test"));
    try testing.expect(isRuleSafeCommand("sh ./x.sh --flag=value"));
    // A paren would close the rule early and strand the tail outside it.
    try testing.expect(!isRuleSafeCommand("sh -c f(1)"));
    try testing.expect(!isRuleSafeCommand("echo ("));
    // A newline would split one stored rule into two.
    try testing.expect(!isRuleSafeCommand("npm test\nsomething-else"));
    try testing.expect(!isRuleSafeCommand("npm test\r"));
    // A control character cannot be audited in /permissions.
    try testing.expect(!isRuleSafeCommand("npm test\x1b[2J"));
    // A trailing `:*` is the documented PREFIX form, so storing it as an
    // "exact" rule would silently widen it to a prefix.
    try testing.expect(!isRuleSafeCommand("curl:*"));
    try testing.expect(!isRuleSafeCommand(""));
}

test "ruleFor never emits a rule that could be read as something else" {
    // The invariant rather than one crafted input, because what reaches
    // `ruleFor` has already been through `arg_parse`: its pair scanner tracks
    // nesting and quoting, so `command=sh -c g(1)` is handed back truncated
    // at the paren rather than verbatim. A test that asserted null for that
    // one input was asserting the PARSER's behaviour, not this module's, and
    // failed for that reason. What this module owes its caller is that
    // whatever it does return cannot be misread once it sits inside
    // `Tool(...)`.
    const cases = [_][]const u8{
        "command=npm run build",
        "command=sh ./deploy.sh",
        "command=sh -c g(1)",
        "command=echo hi",
        "url=https://example.org/a",
    };
    for (cases) |args| {
        const tool: []const u8 = if (std.mem.startsWith(u8, args, "url=")) "WebFetch" else "Bash";
        const maybe = try ruleFor(testing.allocator, tool, args);
        if (maybe) |rule| {
            defer testing.allocator.free(rule);
            try testing.expect(std.mem.endsWith(u8, rule, ")"));
            // Exactly one paren pair: the one this module added.
            try testing.expectEqual(@as(usize, 1), std.mem.count(u8, rule, "("));
            try testing.expectEqual(@as(usize, 1), std.mem.count(u8, rule, ")"));
            for (rule) |c| try testing.expect(c >= 0x20);
            // Never the unbounded tool-wide rule.
            try testing.expect(!std.mem.eql(u8, rule, "Bash"));
        }
    }
}
