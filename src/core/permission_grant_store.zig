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
const state_file = @import("state_file.zig");
const std_io = @import("std_io.zig");
const parse_helpers = @import("parse_helpers.zig");
const command_prefix = @import("command_prefix.zig");
const bash_ast = @import("bash_ast.zig");
const bash_read_only = @import("bash_read_only.zig");
const bash_segment_permission = @import("bash_segment_permission.zig");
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
/// For Bash this is `Bash(<content>)` with the content `bashRuleContent`
/// derives -- the same function `agent_tools` uses to build the prompt's
/// "Suggested allow-rules:" line, so the rule that gets saved is the rule the
/// dialog named, which is the promise the docs make ("a rule you save from a
/// prompt covers only what its option named"). For WebFetch it is the
/// `domain:<host>` form.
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
    const content = (try bashRuleContent(allocator, command)) orelse return null;
    defer allocator.free(content);
    return try std.fmt.allocPrint(allocator, "Bash({s})", .{content});
}

/// Every rule to save for an approved call, or null when none can be
/// derived. One rule for everything but a compound Bash command, which gets
/// one per segment (`bashRuleContents`). Caller owns the slice and each
/// rule; free with `freeRules`.
pub fn rulesFor(
    allocator: std.mem.Allocator,
    tool_name: []const u8,
    args: []const u8,
) !?[][]u8 {
    if (!persistsAcrossSessions(tool_name)) return null;
    const is_bash = std.mem.eql(u8, tool_name, "Bash") or std.mem.eql(u8, tool_name, "bash") or std.mem.eql(u8, tool_name, "shell");
    if (!is_bash) {
        const one = (try ruleFor(allocator, tool_name, args)) orelse return null;
        errdefer allocator.free(one);
        const list = try allocator.alloc([]u8, 1);
        list[0] = one;
        return list;
    }
    const command = arg_parse.getArg(args, "command") orelse return null;
    const contents = (try bashRuleContents(allocator, command)) orelse return null;
    defer freeRules(allocator, contents);
    const list = try allocator.alloc([]u8, contents.len);
    var filled: usize = 0;
    errdefer {
        for (list[0..filled]) |r| allocator.free(r);
        allocator.free(list);
    }
    for (contents) |content| {
        list[filled] = try std.fmt.allocPrint(allocator, "Bash({s})", .{content});
        filled += 1;
    }
    return list;
}

pub fn freeRules(allocator: std.mem.Allocator, rules: [][]u8) void {
    for (rules) |r| allocator.free(r);
    allocator.free(rules);
}

/// The contents of the `Bash(...)` rules that record an approval of
/// `command`, or null when none can be derived safely. Caller owns the
/// result; free with `freeRules`.
///
/// A single command gets the one rule `bashRuleContent` derives. A compound
/// or piped command is never matched as a whole: `bash_segment_permission`
/// judges each segment against the rules on its own, so a rule naming the
/// whole text admitted nothing the next time the same command came. It
/// gets one rule per segment instead -- each derived the way a single
/// command's is, read-only segments skipped because they need no rule --
/// so the same command runs unasked next time, segment by segment. A
/// subshell or command group, a command the analyzer cannot read, or any
/// segment with no safe rule gives null, and the grant stays
/// session-scoped.
pub fn bashRuleContents(allocator: std.mem.Allocator, command: []const u8) !?[][]u8 {
    if (!bash_segment_permission.isCompoundOrPiped(command)) {
        const one = (try bashRuleContent(allocator, command)) orelse return null;
        errdefer allocator.free(one);
        const list = try allocator.alloc([]u8, 1);
        list[0] = one;
        return list;
    }
    var analysis = try bash_ast.analyze(allocator, command);
    defer analysis.deinit(allocator);
    if (analysis.parse_aborted or analysis.structure.has_subshell or analysis.structure.has_command_group) return null;

    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |r| allocator.free(r);
        out.deinit(allocator);
    }
    for (analysis.structure.segments) |segment| {
        const trimmed = std.mem.trim(u8, segment, " \t\r\n");
        if (trimmed.len == 0 or bash_read_only.isReadOnly(trimmed)) continue;
        const content = (try bashRuleContent(allocator, trimmed)) orelse {
            for (out.items) |r| allocator.free(r);
            out.deinit(allocator);
            return null;
        };
        const seen = for (out.items) |existing| {
            if (std.mem.eql(u8, existing, content)) break true;
        } else false;
        if (seen) {
            allocator.free(content);
            continue;
        }
        try out.append(allocator, content);
    }
    if (out.items.len == 0) {
        out.deinit(allocator);
        return null;
    }
    return try out.toOwnedSlice(allocator);
}

/// The content of the `Bash(...)` rule that records an approval of `command`,
/// or null when none can be derived safely. Caller owns the result.
///
/// Two sources, in order, and the order is the whole of the safety argument.
///
/// 1. `command_prefix.extract`'s heuristic prefix -- `npm run build` ->
///    `npm run`, `git -C /repo status --short` -> `git status` -- but **only
///    when it names at least two words**. A one-word prefix is not a prefix
///    of the command, it is the command's NAME, and zcode matches a glob-free
///    `Bash(...)` rule as a word-aligned prefix
///    (`permission_rules.hasWordPrefix`), so `Bash(rm)` is a standing grant
///    for every `rm` in the repository. `extract` collapses to the bare
///    command word for any command with no known subcommand, so that was
///    reachable from one `a` keypress on `rm -rf build`: a rule orders of
///    magnitude broader than the call that was approved, which is the one
///    direction a permission gate may never drift.
///
/// 2. Otherwise the **exact command**. That covers the approved call and,
///    under the same word-prefix matching, calls that extend it with further
///    arguments (`sh ./deploy.sh` also admits `sh ./deploy.sh --force`) --
///    broader than the literal call, far narrower than any prefix of it, and
///    never a different command. It is deliberately NOT narrowed to a bare
///    `Bash` rule or widened to one: `command_prefix.extract` refuses to turn
///    a bare shell into a prefix, because `Bash(sh)` would allow every shell
///    invocation there is, and that refusal is right.
///
/// Both arms go through `isRuleSafeCommand`, and null -- the grant stays
/// session-scoped -- is the answer whenever neither arm is safe to store.
pub fn bashRuleContent(allocator: std.mem.Allocator, command: []const u8) !?[]u8 {
    if (command_prefix.extract(allocator, command) catch null) |prefix| {
        var keep = false;
        defer if (!keep) allocator.free(prefix);
        if (wordCount(prefix) >= 2 and isRuleSafeCommand(prefix)) {
            keep = true;
            return prefix;
        }
    }
    const exact = std.mem.trim(u8, command, " \t\r\n");
    if (!isRuleSafeCommand(exact)) return null;
    return try allocator.dupe(u8, exact);
}

fn wordCount(text: []const u8) usize {
    var n: usize = 0;
    var it = std.mem.tokenizeAny(u8, text, " \t\r\n");
    while (it.next()) |_| n += 1;
    return n;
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
    const rules = (rulesFor(allocator, tool_name, args) catch null) orelse return;
    defer freeRules(allocator, rules);

    const path = std.fs.path.join(allocator, &.{ repo_root, ".claude", "settings.local.json" }) catch return;
    defer allocator.free(path);

    for (rules) |rule| appendAllowRule(allocator, path, rule) catch return;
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
///
/// Which is why a file that exists and does not read as a JSON **object** is
/// refused with `error.UnreadableSettings` and left untouched. Copying a key
/// forward requires having read it; a trailing comma, a `//` comment, a
/// half-saved file or a top-level array or string means every key is
/// unreadable, so there is nothing to copy and the merge has no safe result.
/// Swallowing the parse error and writing a fresh root holding only
/// `permissions.allow` is precisely the escalation above: one `a` keypress at
/// a prompt would take the user's `deny` and `ask` lists with it. The caller
/// (`record`) treats the refusal as "the grant stays session-scoped", which
/// costs a prompt in a later session and nothing more. A file that is empty
/// or only whitespace has no keys to lose and is not refused.
pub fn appendAllowRule(
    allocator: std.mem.Allocator,
    settings_path: []const u8,
    rule: []const u8,
) !void {
    if (std.fs.path.dirname(settings_path)) |dir| {
        if (dir.len > 0) std.Io.Dir.cwd().createDirPath(rt.io, dir) catch {};
    }
    var held = try state_file.Lock.hold(allocator, settings_path);
    defer held.release();

    const existing = std.Io.Dir.cwd().readFileAlloc(rt.io, settings_path, allocator, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => try allocator.dupe(u8, ""),
        else => return err,
    };
    defer allocator.free(existing);

    var parsed: ?std.json.Parsed(std.json.Value) = null;
    defer if (parsed) |*p| p.deinit();
    const body = std.mem.trim(u8, parse_helpers.stripBom(existing), " \t\r\n");
    if (body.len > 0) {
        parsed = parse_helpers.parseJsonBounded(std.json.Value, allocator, body) catch
            return error.UnreadableSettings;
        if (parsed.?.value != .object) return error.UnreadableSettings;
    }

    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const sa = scratch.allocator();

    var allow_list = std.json.Array.init(sa);
    var perm_map: std.json.ObjectMap = .empty;

    // `parsed`, when present, is an object: anything else was refused above.
    if (parsed) |p| {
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
    try allow_list.append(.{ .string = try sa.dupe(u8, rule) });
    try perm_map.put(sa, "allow", .{ .array = allow_list });

    var root_map: std.json.ObjectMap = .empty;
    if (parsed) |p| {
        var it = p.value.object.iterator();
        while (it.next()) |kv| {
            if (std.mem.eql(u8, kv.key_ptr.*, "permissions")) continue;
            try root_map.put(sa, kv.key_ptr.*, kv.value_ptr.*);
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

test "appendAllowRule refuses a settings file it cannot read as a JSON object" {
    // The regression: a file that does not parse used to be REPLACED by a
    // fresh root holding only `permissions.allow`, so a trailing comma or a
    // `//` comment in the user's settings turned one `a` keypress into the
    // loss of every `deny` rule they had. Nothing may be written here.
    const unparsable = [_][]const u8{
        // A trailing comma.
        \\{"permissions":{"deny":["Bash(curl:*)"],}}
        ,
        // A comment, which JSON does not have.
        \\{ // mine
        \\  "permissions":{"deny":["Bash(curl:*)"]}}
        ,
        // Half-saved.
        \\{"permissions":{"deny":["Bash(curl:*)"
        ,
        // A root that parses but is not an object: every key the merge wants
        // to copy forward is absent, so there is nothing safe to rewrite.
        \\["Bash(curl:*)"]
        ,
        \\"nope"
        ,
    };

    for (unparsable) |body| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const dir = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
        defer testing.allocator.free(dir);

        try tmp.dir.createDirPath(rt.io, ".claude");
        try tmp.dir.writeFile(rt.io, .{ .sub_path = ".claude/settings.local.json", .data = body });

        const path = try std.fs.path.join(testing.allocator, &.{ dir, ".claude", "settings.local.json" });
        defer testing.allocator.free(path);

        try testing.expectError(error.UnreadableSettings, appendAllowRule(testing.allocator, path, "Bash(npm run)"));

        // Byte-for-byte unchanged: not merged, not rewritten, not truncated.
        const after = try std.Io.Dir.cwd().readFileAlloc(rt.io, path, testing.allocator, .limited(64 * 1024));
        defer testing.allocator.free(after);
        try testing.expectEqualStrings(body, after);

        // And no stray atomic-write temp file left behind.
        const tmp_path = try std.fmt.allocPrint(testing.allocator, "{s}.tmp", .{path});
        defer testing.allocator.free(tmp_path);
        try testing.expect(std.Io.Dir.cwd().readFileAlloc(rt.io, tmp_path, testing.allocator, .limited(64)) == error.FileNotFound);
    }
}

test "record leaves an unparsable settings file alone rather than escalating" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(dir);

    const body =
        \\{"permissions":{"deny":["Bash(rm:*)"],"ask":["Bash(git push:*)"]},}
    ;
    try tmp.dir.createDirPath(rt.io, ".claude");
    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".claude/settings.local.json", .data = body });

    // The whole point of `record`'s best-effort contract: the grant stays
    // session-scoped and the file survives.
    record(testing.allocator, dir, "Bash", "command=npm run build");

    const path = try std.fs.path.join(testing.allocator, &.{ dir, ".claude", "settings.local.json" });
    defer testing.allocator.free(path);
    const after = try std.Io.Dir.cwd().readFileAlloc(rt.io, path, testing.allocator, .limited(64 * 1024));
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(body, after);
}

test "appendAllowRule treats a whitespace-only file as empty rather than refusing" {
    // Nothing can be lost from a file with no keys in it, so this one is not
    // the fail-closed case -- refusing it would cost the user the rule for
    // ever with nothing gained.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(dir);

    try tmp.dir.createDirPath(rt.io, ".claude");
    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".claude/settings.local.json", .data = "\n  \n" });

    const path = try std.fs.path.join(testing.allocator, &.{ dir, ".claude", "settings.local.json" });
    defer testing.allocator.free(path);
    try appendAllowRule(testing.allocator, path, "Bash(npm run)");

    const body = try std.Io.Dir.cwd().readFileAlloc(rt.io, path, testing.allocator, .limited(64 * 1024));
    defer testing.allocator.free(body);
    try testing.expect(std.mem.indexOf(u8, body, "Bash(npm run)") != null);
}

test "the rule ruleFor saves matches the approved call and not a different one" {
    // The regression this is here for: `command_prefix.extract` collapses a
    // command with no known subcommand to its bare command WORD, and zcode
    // matches a glob-free `Bash(...)` rule as a word-aligned prefix -- so
    // `Bash(rm)` persisted from one `rm -rf build` approval auto-approved
    // every future `rm` in the repository.
    const permission_rules = @import("permission_rules.zig");
    const Case = struct {
        command: []const u8,
        other: []const u8,
    };
    const cases = [_]Case{
        .{ .command = "rm -rf build", .other = "rm -rf /" },
        .{ .command = "sh ./deploy.sh", .other = "sh ./wipe.sh" },
        .{ .command = "chmod 777 one.txt", .other = "chmod 777 /etc/passwd" },
        .{ .command = "npm run build", .other = "yarn run build" },
        .{ .command = "curl https://example.org/a", .other = "curl https://evil.example/x" },
    };

    for (cases) |c| {
        const args = try std.fmt.allocPrint(testing.allocator, "command={s}", .{c.command});
        defer testing.allocator.free(args);
        const rule = (try ruleFor(testing.allocator, "Bash", args)) orelse return error.TestUnexpectedResult;
        defer testing.allocator.free(rule);

        try testing.expect(std.mem.startsWith(u8, rule, "Bash("));
        try testing.expect(std.mem.endsWith(u8, rule, ")"));
        const content = rule["Bash(".len .. rule.len - 1];

        // It must cover what the user approved...
        try testing.expect(permission_rules.allowRuleContentMatchesCommand(c.command, content));
        // ...and nothing materially different.
        try testing.expect(!permission_rules.allowRuleContentMatchesCommand(c.other, content));
    }
}

test "ruleFor never persists a bare command word for a command that had arguments" {
    // A one-token rule content is a command-wide grant under word-prefix
    // matching. It is only ever acceptable when the approved command WAS that
    // one token.
    const commands = [_][]const u8{
        "rm -rf build",
        "chmod 777 one.txt",
        "kill -9 1234",
        "dd if=/dev/zero of=./x",
        "sh ./deploy.sh",
    };
    for (commands) |command| {
        const args = try std.fmt.allocPrint(testing.allocator, "command={s}", .{command});
        defer testing.allocator.free(args);
        const rule = (try ruleFor(testing.allocator, "Bash", args)) orelse continue;
        defer testing.allocator.free(rule);
        const content = rule["Bash(".len .. rule.len - 1];
        var words = std.mem.tokenizeAny(u8, content, " \t");
        _ = words.next();
        try testing.expect(words.next() != null);
    }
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
