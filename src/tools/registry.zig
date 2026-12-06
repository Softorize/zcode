const std = @import("std");
const rt = @import("zcode_runtime");
const tool_dispatch = @import("tool_dispatch.zig");
const tool_schemas = @import("tool_schemas.zig");
const arg_parse = @import("arg_parse.zig");
const shell_tool = @import("shell.zig");
const bash_security = @import("bash_security.zig");

pub const ToolExecutionRequest = tool_dispatch.ToolExecutionRequest;
pub const ToolVisibilityFilter = tool_dispatch.ToolVisibilityFilter;

/// Pure dispatch entry point. The single tool gate
/// (`agent_tools.executeToolCall`) calls this after every gate passes.
pub const dispatch = tool_dispatch.dispatch;
pub const dispatchDetailed = tool_dispatch.dispatchDetailed;
pub const DispatchOutcome = tool_dispatch.DispatchOutcome;

pub const builtinSchemas = tool_schemas.builtinSchemas;
pub const collectSchemas = tool_schemas.collectSchemas;
pub const collectSchemasWithOptions = tool_schemas.collectSchemasWithOptions;
pub const McpAdvertiseOptions = tool_schemas.McpAdvertiseOptions;
pub const SessionShape = tool_schemas.SessionShape;
pub const SearchToolSet = tool_schemas.SearchToolSet;
pub const DisclosedToolSet = tool_schemas.DisclosedToolSet;
pub const isSearchToolName = tool_schemas.isSearchToolName;
pub const toolNameListNamesTool = tool_schemas.toolNameListNamesTool;
pub const TASK_TRACKING_TOOL_NAMES = tool_schemas.TASK_TRACKING_TOOL_NAMES;
pub const LEGACY_TASK_TRACKING_TOOL_NAME = tool_schemas.LEGACY_TASK_TRACKING_TOOL_NAME;
pub const isAnyTaskTrackingToolName = tool_schemas.isAnyTaskTrackingToolName;
pub const search_tools_out_of_default_set = tool_schemas.search_tools_out_of_default_set;
pub const ToolSet = tool_schemas.ToolSet;
pub const collectToolSet = tool_schemas.collectToolSet;
pub const collectDeferredMcpToolNames = tool_schemas.collectDeferredMcpToolNames;
pub const freeToolNames = tool_schemas.freeToolNames;
pub const freeSchemas = tool_schemas.freeSchemas;
pub const hasStructuredOutput = tool_schemas.hasStructuredOutput;
pub const withEagerStructuredOutput = tool_schemas.withEagerStructuredOutput;
pub const maxResultSizeForTool = tool_schemas.maxResultSizeForTool;
pub const getArg = arg_parse.getArg;

/// The dispatch-adjacent execution gates that sit just before a tool
/// actually runs:
///   - empty-workspace exploration guard
///   - shell command structural validation (empty / null-byte / over-long)
///   - shell interactive / redirect-tool reroutes (skipped under
///     danger-full-access)
///
/// Returns a synthetic, model-readable block/reroute output when a gate
/// trips, or `null` to proceed to `dispatch`. Policy classification,
/// approval, sandbox, permission rules, plugins and hooks all live
/// upstream in the single tool gate (`agent_tools.executeToolCall`); this
/// is deliberately the dispatch-adjacent slice only, so the whole gate
/// sequence reads top-to-bottom in one place and `classifyTool` runs once.
///
/// Empty-workspace rationale: when the workspace has no source files,
/// inspection-only tools waste rounds and trip the empty-response stall
/// path. The dynamic system policy ASKS the model to skip them; some
/// models ignore the ask, so this ENFORCES it at dispatch time, steering
/// toward Write / WebFetch / AskUserQuestion.
pub fn applyExecutionGates(allocator: std.mem.Allocator, req: ToolExecutionRequest) !?[]u8 {
    if (shouldBlockOnEmptyWorkspace(req)) {
        return try renderEmptyWorkspaceBlock(allocator, req.name);
    }

    if (isShellToolName(req.name)) {
        const command = arg_parse.getArg(req.args, "command") orelse req.args;
        // validateCommandInput blocks empty / null-byte / over-long
        // commands; those are structural problems that SHOULD fire even
        // under danger-full-access (you never meant to run an empty
        // string), so we do NOT bypass this one.
        if (bash_security.validateCommandInput(command)) |reason| {
            return try shell_tool.formatInvalidCommand(allocator, command, reason);
        }

        // danger-full-access is the explicit user opt-in to unrestricted
        // operation, so skip the redirect-tool and interactive reroutes.
        // Mirrors the bypass in shell.zig::run so the agent can use
        // head/grep/find/ssh/etc. directly under the dangerous profile.
        if (!std.mem.eql(u8, req.sandbox_profile, "danger-full-access")) {
            const analysis = bash_security.analyzeCommand(command);
            switch (analysis.kind) {
                .interactive => return try shell_tool.formatInteractiveReroute(allocator, command, analysis.reason),
                .redirect_tool => return try shell_tool.formatToolRedirect(allocator, command, analysis.reason),
                else => {},
            }
        }
    }

    return null;
}

fn isShellToolName(name: []const u8) bool {
    return std.mem.eql(u8, name, "shell") or std.mem.eql(u8, name, "Bash") or std.mem.eql(u8, name, "bash");
}

/// Inspection-only tool names that produce no useful signal when the
/// workspace has no source files. Matches both snake_case primaries
/// and Claude-Code-style aliases.
fn isExplorationToolName(name: []const u8) bool {
    const names = [_][]const u8{
        "Grep",       "grep",
        "Glob",       "glob",
        "Read",       "read",
        "file_read",  "ListDir",
        "list_dir",   "Stat",
        "stat",       "GitStatus",
        "git_status", "GitDiff",
        "git_diff",   "GitLog",
        "git_log",
    };
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// True when the shell command walks the workspace looking for what is in it
/// (ls / find / tree / du / grep / rg), which is the shape that adds nothing on
/// an empty workspace: there is nothing to find, so the round is spent learning
/// what the dispatch layer already knows.
///
/// Deliberately NOT included: a command that NAMES its target -- `cat report.txt`,
/// `head x`, `wc -l x`, `stat x`, `file x`. Those are not discovery. They answer
/// a definite question in one round, and on an empty workspace the answer ("no
/// such file or directory") is the useful result rather than a wasted round --
/// which is exactly what a user who asked "show me the contents of the report"
/// needs to hear. Blocking them instead told the model the workspace was empty
/// and asked it to write a file, which is not an answer to that question.
///
/// The check is a whitespace-tolerant prefix match on the first command token.
fn isExplorationShellCommand(command: []const u8) bool {
    const trimmed = std.mem.trimStart(u8, command, " \t");
    const prefixes = [_][]const u8{
        "ls ",   "ls\n",   "ls\t",
        "find ", "find\n", "find\t",
        "grep ", "grep\n", "grep\t",
        "rg ",   "rg\n",   "rg\t",
        "tree ", "tree\n", "tree\t",
        "du ",   "du\n",   "du\t",
    };
    for (prefixes) |p| {
        if (std.mem.startsWith(u8, trimmed, p)) return true;
    }
    // Bare "ls" / "tree" with no args at all.
    const bare = std.mem.trimEnd(u8, trimmed, " \t\r\n");
    if (std.mem.eql(u8, bare, "ls") or std.mem.eql(u8, bare, "tree")) return true;
    return false;
}

/// Does this exploration call NAME a path that exists?
///
/// The same line `isExplorationShellCommand` already draws, applied to the
/// tool calls: `Grep(path=docs)` on a `docs` directory that is there is not
/// discovery of an empty workspace, it is a definite question with a real
/// answer, and the guard's own rationale -- "they cannot return useful
/// results" -- does not hold for it. `workspaceIsEffectivelyEmpty` counts a
/// `docs/` tree as scratch, so a workspace whose only content is the
/// directory the model was asked to search reads as empty and the search was
/// refused with a message telling the model to write a source file instead.
///
/// A call with no path argument is still discovery (`Grep(pattern=x)` searches
/// the whole workspace), and a path that does not exist is still a search for
/// something that is not there, so both keep the block.
fn namesAnExistingPath(req: ToolExecutionRequest) bool {
    const raw = arg_parse.primaryPathArg(req.args) orelse return false;
    const path = std.mem.trim(u8, raw, " \t\"'");
    return pathExistsIn(req.cwd, path);
}

/// Does `path` -- absolute, or relative to `cwd` -- exist?
fn pathExistsIn(cwd: []const u8, path: []const u8) bool {
    if (path.len == 0) return false;
    if (std.fs.path.isAbsolute(path)) {
        std.Io.Dir.accessAbsolute(rt.io, path, .{}) catch return false;
        return true;
    }
    var dir = (if (std.fs.path.isAbsolute(cwd))
        std.Io.Dir.openDirAbsolute(rt.io, cwd, .{})
    else
        std.Io.Dir.cwd().openDir(rt.io, cwd, .{})) catch return false;
    defer dir.close(rt.io);
    dir.access(rt.io, path, .{}) catch return false;
    return true;
}

/// Does this exploration SHELL command name a path that exists?
///
/// The shell half of `namesAnExistingPath`, drawing the same line on the same
/// grounds. `workspaceIsEffectivelyEmpty` counts a `notes/` tree as scratch,
/// so a workspace whose only content is the directory the model was asked to
/// list reads as empty -- and `ls notes/*.md`, which the permission docs name
/// as a command that runs without a prompt ("Commands such as `ls *.ts` and
/// `head src/*.py` run without a prompt despite the unquoted glob"), came back
/// as steering text telling the model to write a source file instead. A
/// zcode-only round-saving heuristic must not stand in front of documented
/// behaviour, and the commonest command a model writes is the worst possible
/// place for it to be wrong.
///
/// Naming the workspace ROOT (`.`, `..`, `/`) or no path at all is still
/// whole-workspace discovery, which is exactly what the guard is for, so those
/// keep the block. An operand carrying a glob is resolved down to its longest
/// glob-free leading directory (`notes/*.md` -> `notes`): the shell expands
/// the glob inside a directory that is either there or not, and that is the
/// question being asked.
fn shellCommandNamesExistingPath(cwd: []const u8, command: []const u8) bool {
    const operand = pathOperand(command) orelse return false;
    if (namesTheWorkspaceRoot(operand)) return false;
    const probe = globFreeLeadingPath(operand) orelse return false;
    if (namesTheWorkspaceRoot(probe)) return false;
    return pathExistsIn(cwd, probe);
}

/// The word of `command` that holds its first path operand, or null when the
/// command names no path this scan is sure about.
///
/// Quote-naive by design: a surrounding quote pair is trimmed, and anything
/// stranger resolves to a path that is not there, which keeps the block.
/// A shell operator or an expansion ends the scan rather than being read as a
/// path, because what follows one is not this command's operand.
fn pathOperand(command: []const u8) ?[]const u8 {
    var it = std.mem.tokenizeAny(u8, command, " \t\r\n");
    const command_word = it.next() orelse return null;
    // `grep`/`rg` take the PATTERN first and the paths after it; the other
    // commands in the exploration set take the path first.
    var skip: usize = if (std.mem.eql(u8, command_word, "grep") or
        std.mem.eql(u8, command_word, "rg")) 1 else 0;
    while (it.next()) |word| {
        if (word.len == 0) continue;
        if (word[0] == '-') continue;
        if (std.mem.indexOfAny(u8, word, "|&;<>$`()") != null) return null;
        const trimmed = std.mem.trim(u8, word, "\"'");
        if (trimmed.len == 0) continue;
        if (skip > 0) {
            skip -= 1;
            continue;
        }
        return trimmed;
    }
    return null;
}

/// Is `path` a spelling of the workspace root (or of everything above it)?
fn namesTheWorkspaceRoot(path: []const u8) bool {
    const names = [_][]const u8{ ".", "./", "..", "../", "/" };
    for (names) |n| if (std.mem.eql(u8, path, n)) return true;
    return false;
}

/// `notes/*.md` -> `notes`, `notes/one.md` -> `notes/one.md`, `*.md` -> null,
/// `~/x` -> null: the longest leading path with no glob or expansion
/// metacharacter in it, or null when there is none to resolve against.
fn globFreeLeadingPath(operand: []const u8) ?[]const u8 {
    const meta = std.mem.indexOfAny(u8, operand, "*?[]{}~") orelse return operand;
    const slash = std.mem.lastIndexOfScalar(u8, operand[0..meta], '/') orelse return null;
    if (slash == 0) return null;
    return operand[0..slash];
}

fn shouldBlockOnEmptyWorkspace(req: ToolExecutionRequest) bool {
    const prompt_helpers = @import("../core/prompt_helpers.zig");
    if (!prompt_helpers.workspaceIsEffectivelyEmpty(req.cwd)) return false;
    if (isExplorationToolName(req.name)) return !namesAnExistingPath(req);
    if (isShellToolName(req.name)) {
        const command = arg_parse.getArg(req.args, "command") orelse req.args;
        if (!isExplorationShellCommand(command)) return false;
        return !shellCommandNamesExistingPath(req.cwd, command);
    }
    return false;
}

fn renderEmptyWorkspaceBlock(allocator: std.mem.Allocator, tool_name: []const u8) ![]u8 {
    return std.fmt.allocPrint(
        allocator,
        "[BLOCKED] tool={s} cannot run: the workspace has no source files. " ++
            "Exploration tools (Grep / Glob / Read / ListDir / Stat / Git* / ls / find / cat / tree) " ++
            "are blocked at dispatch on an empty workspace because they cannot return useful results " ++
            "and waste tool rounds.\n\n" ++
            "Next step -- choose one and emit a different tool_call:\n" ++
            "  (a) Write -- create the first source file (manifest + entry point) NOW.\n" ++
            "  (b) WebFetch / WebSearch -- read the docs for any external API named in the prompt.\n" ++
            "  (c) AskUserQuestion ONCE -- only if a required design choice is genuinely missing.\n" ++
            "Do NOT call another exploration tool on this turn.",
        .{tool_name},
    );
}

// Force inclusion of sub-modules for the test runner.
comptime {
    _ = tool_dispatch;
    _ = tool_schemas;
    _ = arg_parse;
}

const testing = std.testing;

test "parse key value args" {
    try testing.expectEqualStrings("src/main.zig", getArg("path=src/main.zig;append=false", "path").?);
    try testing.expectEqualStrings("[\"Approve\",\"Discuss\"]", getArg("question=\"Continue?\",choices=[\"Approve\",\"Discuss\"]", "choices").?);
    try testing.expectEqualStrings("README.md", getArg("\"path\":\"README.md\", \"max_bytes\":1024", "path").?);
    try testing.expect(getArg("x=1", "missing") == null);
}

test "isExplorationToolName covers both snake and Pascal names" {
    try testing.expect(isExplorationToolName("Grep"));
    try testing.expect(isExplorationToolName("Glob"));
    try testing.expect(isExplorationToolName("Read"));
    try testing.expect(isExplorationToolName("file_read"));
    try testing.expect(isExplorationToolName("GitStatus"));
    try testing.expect(isExplorationToolName("git_status"));
    try testing.expect(isExplorationToolName("ListDir"));
    try testing.expect(!isExplorationToolName("Write"));
    try testing.expect(!isExplorationToolName("WebFetch"));
    try testing.expect(!isExplorationToolName("Bash"));
}

test "isExplorationShellCommand catches commands that walk the workspace" {
    try testing.expect(isExplorationShellCommand("ls -la"));
    try testing.expect(isExplorationShellCommand("ls"));
    try testing.expect(isExplorationShellCommand("find . -name '*.zig'"));
    try testing.expect(isExplorationShellCommand("tree"));
    try testing.expect(isExplorationShellCommand("  grep -r foo ."));
    try testing.expect(isExplorationShellCommand("du -sh ."));
    try testing.expect(!isExplorationShellCommand("mkdir -p src"));
    try testing.expect(!isExplorationShellCommand("mix new myapp"));
    try testing.expect(!isExplorationShellCommand("npm init -y"));
    try testing.expect(!isExplorationShellCommand("git init"));
}

test "isExplorationShellCommand lets a command that names its target through" {
    // These answer a definite question in one round. On an empty workspace the
    // answer is "no such file or directory", which is the result the user asked
    // for -- not a wasted round that needs steering toward Write.
    try testing.expect(!isExplorationShellCommand("cat report.txt"));
    try testing.expect(!isExplorationShellCommand("head -n 5 notes.md"));
    try testing.expect(!isExplorationShellCommand("tail -f app.log"));
    try testing.expect(!isExplorationShellCommand("wc -l data.csv"));
    try testing.expect(!isExplorationShellCommand("stat build.zig"));
    try testing.expect(!isExplorationShellCommand("file archive.zip"));
}

test "bench-r20: an exploration call that names an existing path is not blocked" {
    // `workspaceIsEffectivelyEmpty` counts `docs/` as scratch, so a workspace
    // whose only content is the directory the model was asked to search reads
    // as empty -- and the guard refused the search with a message telling the
    // model to write a source file instead. A call that NAMES a path that is
    // there answers a definite question, which is the line
    // `isExplorationShellCommand` already draws for shell commands.
    const test_helpers = @import("../core/test_helpers.zig");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    try tmp.dir.createDirPath(rt.io, "docs");
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "docs/hit.txt", .data = "NEEDLE\n" });

    const prompt_helpers = @import("../core/prompt_helpers.zig");
    try testing.expect(prompt_helpers.workspaceIsEffectivelyEmpty(cwd));

    // Named, and there: the search runs.
    try testing.expect(!shouldBlockOnEmptyWorkspace(.{
        .name = "Grep",
        .args = "pattern=NEEDLE;path=docs",
        .cwd = cwd,
    }));
    const abs = try std.fs.path.join(testing.allocator, &.{ cwd, "docs" });
    defer testing.allocator.free(abs);
    const abs_args = try std.fmt.allocPrint(testing.allocator, "pattern=NEEDLE;path={s}", .{abs});
    defer testing.allocator.free(abs_args);
    try testing.expect(!shouldBlockOnEmptyWorkspace(.{
        .name = "Grep",
        .args = abs_args,
        .cwd = cwd,
    }));

    // No path at all is still whole-workspace discovery, and a path that is
    // not there is still a search for something absent.
    try testing.expect(shouldBlockOnEmptyWorkspace(.{
        .name = "Grep",
        .args = "pattern=NEEDLE",
        .cwd = cwd,
    }));
    try testing.expect(shouldBlockOnEmptyWorkspace(.{
        .name = "Grep",
        .args = "pattern=NEEDLE;path=src",
        .cwd = cwd,
    }));
    try testing.expect(shouldBlockOnEmptyWorkspace(.{
        .name = "ListDir",
        .args = "",
        .cwd = cwd,
    }));
}

test "bench-r24: a shell command that names an existing path is not blocked" {
    // `ls notes/*.md` is a command the permission docs name as running
    // WITHOUT a prompt ("Commands such as `ls *.ts` and `head src/*.py` run
    // without a prompt despite the unquoted glob") -- and it came back as
    // zcode's own empty-workspace steering text, because
    // `workspaceIsEffectivelyEmpty` counts a `notes/` tree as scratch and the
    // shell branch of the guard had no carve-out for a command that names a
    // real path. The tool-name branch has had one since bench-r20; this is
    // the same line, drawn on the shell side.
    const test_helpers = @import("../core/test_helpers.zig");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    try tmp.dir.createDirPath(rt.io, "notes");
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "notes/one.md", .data = "ONE\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "notes/two.md", .data = "TWO\n" });

    const prompt_helpers = @import("../core/prompt_helpers.zig");
    try testing.expect(prompt_helpers.workspaceIsEffectivelyEmpty(cwd));

    // Named, and there: the listing runs.
    for ([_][]const u8{
        "command=ls notes/*.md",
        "command=ls notes",
        "command=ls -la notes/one.md",
        "command=find notes -name '*.md'",
        "command=du -sh notes",
        "command=grep -r ONE notes",
        "command=tree notes",
    }) |args| {
        testing.expect(!shouldBlockOnEmptyWorkspace(.{
            .name = "Bash",
            .args = args,
            .cwd = cwd,
        })) catch |err| {
            std.debug.print("expected NOT blocked: {s}\n", .{args});
            return err;
        };
    }

    // Whole-workspace discovery, or a path that is not there: the guard still
    // holds. Naming the root is the shape it exists for.
    for ([_][]const u8{
        "command=ls",
        "command=ls -la",
        "command=ls .",
        "command=ls ./",
        "command=find . -name '*.zig'",
        "command=tree",
        "command=ls src",
        "command=ls src/*.zig",
        "command=ls *.md",
        "command=grep -r ONE .",
        "command=grep -r ONE",
        "command=ls ~/notes",
        "command=ls $DIR",
    }) |args| {
        testing.expect(shouldBlockOnEmptyWorkspace(.{
            .name = "Bash",
            .args = args,
            .cwd = cwd,
        })) catch |err| {
            std.debug.print("expected blocked: {s}\n", .{args});
            return err;
        };
    }
}

test "renderEmptyWorkspaceBlock surfaces the tool name and three next steps" {
    const allocator = testing.allocator;
    const out = try renderEmptyWorkspaceBlock(allocator, "Grep");
    defer allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "tool=Grep cannot run") != null);
    try testing.expect(std.mem.indexOf(u8, out, "(a) Write") != null);
    try testing.expect(std.mem.indexOf(u8, out, "(b) WebFetch") != null);
    try testing.expect(std.mem.indexOf(u8, out, "(c) AskUserQuestion") != null);
}
