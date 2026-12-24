//! The `includeGitInstructions` gate: one resolver for every documented way
//! an operator can keep zcode's two built-in git surfaces out of a request.
//!
//! The docs name exactly two surfaces and pair them deliberately
//! (code.claude.com/docs/en/settings-reference#includegitinstructions):
//! "Claude Code gives Claude two git-related pieces of context: its built-in
//! instructions for how to write commits and pull requests, in the Bash tool's
//! description, and a git status snapshot of your repository. The snapshot
//! holds the current branch, the main branch, `git status` output, and recent
//! commits." In zcode those are, respectively, the `# Git` section of
//! `tools/tool_descriptions.SHELL` and the `git-status`/`git-diff` context
//! blocks `core/context.gather` assembles.
//!
//! Three documented triggers turn them off, and they are one decision rather
//! than three features, which is why they live in one module:
//!
//!   1. `includeGitInstructions: false` in any settings file ("Scope: Any
//!      file", "Default: `true`") -- read across `settings_sources.sourceOrder()`
//!      so the normal user/project/local/flag/policy precedence applies. Leaves
//!      BOTH surfaces out.
//!   2. `CLAUDE_CODE_DISABLE_GIT_INSTRUCTIONS` -- "Set to `1` to remove
//!      built-in commit and PR workflow instructions and the git status
//!      snapshot from Claude's context", and it "takes precedence over this key
//!      for one session". Also both surfaces. Because it takes precedence *when
//!      set*, a defined-falsy value (`=0`) forces the instructions back on over
//!      a settings file that disabled them -- the same shape `core/memory_gate`
//!      uses for its own disable flag.
//!   3. A non-interactive run that REPLACED the system prompt: "If you replace
//!      the system prompt in non-interactive mode or the Agent SDK, the session
//!      starts without the snapshot even when this key is `true`." Note the
//!      narrower scope -- the snapshot alone. The commit/PR instructions live in
//!      a tool description, not the system prompt, so replacing the prompt does
//!      not touch them.
//!
//! Everything here is pure except `envOverride`/`settingValue`, so the
//! precedence chain itself is directly unit-testable.

const std = @import("std");
const rt = @import("zcode_runtime");
const env = @import("env.zig");
const settings_sources = @import("settings_sources.zig");
const types = @import("types.zig");

/// The per-session override documented in the env-var table.
pub const ENV_DISABLE = "CLAUDE_CODE_DISABLE_GIT_INSTRUCTIONS";

/// The settings.json key, valid in any settings file.
pub const SETTINGS_KEY = "includeGitInstructions";

/// Which of the two git surfaces this run may carry.
pub const Decision = struct {
    /// The `git-status` / `git-diff` context blocks (`core/context.gather`).
    include_snapshot: bool = true,
    /// The `# Git` commit/PR section of the Bash tool's description.
    include_workflow_instructions: bool = true,

    /// The default: both surfaces present. Used by callers that have no
    /// session to resolve against (unit tests, one-shot helpers).
    pub const all: Decision = .{};

    /// Both surfaces suppressed -- what `includeGitInstructions: false` and
    /// `CLAUDE_CODE_DISABLE_GIT_INSTRUCTIONS=1` both resolve to.
    pub const none: Decision = .{
        .include_snapshot = false,
        .include_workflow_instructions = false,
    };
};

/// What the run looks like, for trigger 3. Both halves must hold: the docs
/// scope the no-snapshot rule to `-p` runs and the Agent SDK, so an
/// interactive session that happens to carry `--system-prompt` keeps its
/// snapshot.
pub const SessionShape = struct {
    /// Headless: `--print`/`-p`, the Agent SDK, any run with no user watching.
    non_interactive: bool = false,
    /// The whole system prompt was replaced rather than appended to --
    /// `--system-prompt`, `--system-prompt-file`, or a custom agent carrying
    /// its own prompt.
    system_prompt_replaced: bool = false,

    pub fn dropsSnapshot(self: SessionShape) bool {
        return self.non_interactive and self.system_prompt_replaced;
    }
};

/// Trigger 2 on its own: `true` = include, `false` = leave out, `null` = the
/// variable says nothing and the settings key decides.
pub fn envOverride() ?bool {
    if (env.isEnvTruthy(ENV_DISABLE)) return false;
    if (env.isEnvDefinedFalsy(ENV_DISABLE)) return true;
    return null;
}

/// Trigger 1 on its own: the merged `includeGitInstructions` across all five
/// disk sources, or `null` when no source defines it.
pub fn settingValue(allocator: std.mem.Allocator, cwd: []const u8) ?bool {
    return settings_sources.mergedScalarBool(allocator, cwd, null, SETTINGS_KEY);
}

/// Triggers 1 and 2 combined: are the built-in git surfaces enabled at all?
/// Default `true`, per the documented default for the key.
pub fn enabled(allocator: std.mem.Allocator, cwd: []const u8) bool {
    if (envOverride()) |v| return v;
    return settingValue(allocator, cwd) orelse true;
}

/// The pure half of the chain: triggers 1+2 already collapsed into
/// `instructions_enabled`, trigger 3 still to apply. Split out so the
/// precedence itself is testable without a settings file or an environment.
pub fn decide(instructions_enabled: bool, shape: SessionShape) Decision {
    if (!instructions_enabled) return .none;
    return .{
        .include_snapshot = !shape.dropsSnapshot(),
        .include_workflow_instructions = true,
    };
}

/// The whole chain. `shape` contributes only trigger 3, which narrows the
/// snapshot and leaves the workflow instructions alone.
pub fn resolve(allocator: std.mem.Allocator, cwd: []const u8, shape: SessionShape) Decision {
    return decide(enabled(allocator, cwd), shape);
}

/// The markdown heading that opens the commit/PR half of the Bash tool
/// description. `withoutWorkflowInstructions` cuts there; the invariant test
/// below fails loudly if that heading ever moves, so the gate cannot quietly
/// become a no-op.
pub const WORKFLOW_SECTION_HEADING = "# Git\n";

/// Does `description` carry the built-in commit/PR workflow section?
pub fn hasWorkflowInstructions(description: []const u8) bool {
    return headingStart(description) != null;
}

/// `description` with its commit/PR workflow section removed. Returns a
/// sub-slice of the input (no allocation) and the input unchanged when there is
/// no such section. The section runs from its heading to the end of the
/// description, which is what the one tool carrying it looks like.
pub fn withoutWorkflowInstructions(description: []const u8) []const u8 {
    const at = headingStart(description) orelse return description;
    return std.mem.trimEnd(u8, description[0..at], " \t\r\n");
}

/// Offset of the workflow heading, only where it really starts a line.
fn headingStart(description: []const u8) ?usize {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, description, from, WORKFLOW_SECTION_HEADING)) |at| {
        from = at + 1;
        if (at != 0 and description[at - 1] != '\n') continue;
        return at;
    }
    return null;
}

/// `schemas` with the commit/PR workflow section cut out of every description
/// that carries it. Returns `null` -- and allocates nothing -- when no schema
/// in the set has one, so the caller can skip the copy on the common path.
///
/// The returned slice is a deep copy owned by the caller, with exactly the
/// field ownership `tool_schemas.freeSchemas` expects. Selecting by content
/// rather than by tool name is deliberate: the setting is about the
/// instructions, and whichever tool description holds them is the one that has
/// to lose them.
pub fn filterWorkflowInstructions(
    allocator: std.mem.Allocator,
    schemas: []const types.ToolSchema,
) !?[]types.ToolSchema {
    var any = false;
    for (schemas) |s| {
        if (hasWorkflowInstructions(s.description)) {
            any = true;
            break;
        }
    }
    if (!any) return null;

    var out = std.array_list.Managed(types.ToolSchema).init(allocator);
    errdefer {
        for (out.items) |s| freeOwnedFields(allocator, s);
        out.deinit();
    }
    try out.ensureUnusedCapacity(schemas.len);
    for (schemas) |s| {
        var copy = s;
        copy.description = withoutWorkflowInstructions(s.description);
        out.appendAssumeCapacity(try dupeSchema(allocator, copy));
    }
    return try out.toOwnedSlice();
}

/// Deep-copy one schema, keeping every non-string field as-is. Mirrors
/// `tool_schemas.dupeSchema` (private there) so the result frees cleanly with
/// `tool_schemas.freeSchemas`.
fn dupeSchema(allocator: std.mem.Allocator, s: types.ToolSchema) !types.ToolSchema {
    const name = try allocator.dupe(u8, s.name);
    errdefer allocator.free(name);
    const description = try allocator.dupe(u8, s.description);
    errdefer allocator.free(description);
    const json_schema = try allocator.dupe(u8, s.json_schema);
    errdefer allocator.free(json_schema);
    const usage_hint = try allocator.dupe(u8, s.usage_hint);
    errdefer allocator.free(usage_hint);
    const search_hint = try allocator.dupe(u8, s.search_hint);
    errdefer allocator.free(search_hint);
    const output_schema = try allocator.dupe(u8, s.output_schema);
    var copy = s;
    copy.name = name;
    copy.description = description;
    copy.json_schema = json_schema;
    copy.usage_hint = usage_hint;
    copy.search_hint = search_hint;
    copy.output_schema = output_schema;
    return copy;
}

fn freeOwnedFields(allocator: std.mem.Allocator, s: types.ToolSchema) void {
    allocator.free(s.name);
    allocator.free(s.description);
    allocator.free(s.json_schema);
    if (s.usage_hint.len > 0) allocator.free(s.usage_hint);
    if (s.search_hint.len > 0) allocator.free(s.search_hint);
    if (s.output_schema.len > 0) allocator.free(s.output_schema);
}

// ── Tests ──────────────────────────────────────────────────────────────

const testing = std.testing;
const test_helpers = @import("test_helpers.zig");

/// A tmp dir standing in for a workspace, with `HOME` pointed at it so the
/// `.user`/`.policy` settings scopes resolve inside it and the developer's own
/// `~/.zcode/settings.json` cannot decide the outcome of a test.
const Workspace = struct {
    tmp: std.testing.TmpDir,
    root: []u8,

    fn init(allocator: std.mem.Allocator) !Workspace {
        var tmp = testing.tmpDir(.{});
        const root = test_helpers.tmpDirCwd(allocator, &tmp) catch |err| {
            tmp.cleanup();
            return err;
        };
        try env.setOverride("HOME", root);
        try env.setOverride("XDG_CONFIG_HOME", "");
        return .{ .tmp = tmp, .root = root };
    }

    fn deinit(self: *Workspace, allocator: std.mem.Allocator) void {
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn writeProjectSettings(self: *Workspace, json: []const u8) !void {
        self.tmp.dir.createDirPath(rt.io, ".claude") catch {};
        try self.tmp.dir.writeFile(rt.io, .{
            .sub_path = ".claude/settings.json",
            .data = json,
        });
    }
};

test "decide: the default carries both git surfaces" {
    const d = decide(true, .{});
    try testing.expect(d.include_snapshot);
    try testing.expect(d.include_workflow_instructions);
}

test "decide: disabled instructions drop both surfaces" {
    const d = decide(false, .{});
    try testing.expect(!d.include_snapshot);
    try testing.expect(!d.include_workflow_instructions);
    // And trigger 3 cannot put either half back.
    try testing.expectEqual(Decision.none, decide(false, .{
        .non_interactive = true,
        .system_prompt_replaced = true,
    }));
}

test "decide: replacing the system prompt non-interactively drops the snapshot only" {
    const headless = decide(true, .{ .non_interactive = true, .system_prompt_replaced = true });
    try testing.expect(!headless.include_snapshot);
    // The commit/PR instructions ride in a tool description, not the system
    // prompt, so a replaced prompt leaves them exactly where they were.
    try testing.expect(headless.include_workflow_instructions);

    // Interactive, or non-interactive without a replacement, keeps it.
    try testing.expect(decide(true, .{ .non_interactive = false, .system_prompt_replaced = true }).include_snapshot);
    try testing.expect(decide(true, .{ .non_interactive = true, .system_prompt_replaced = false }).include_snapshot);
}

test "CLAUDE_CODE_DISABLE_GIT_INSTRUCTIONS=1 drops both surfaces" {
    env.clearOverrides();
    defer env.clearOverrides();

    var ws = try Workspace.init(testing.allocator);
    defer ws.deinit(testing.allocator);

    try env.setOverride(ENV_DISABLE, "1");
    try testing.expectEqual(@as(?bool, false), envOverride());
    try testing.expectEqual(Decision.none, resolve(testing.allocator, ws.root, .{}));
}

test "includeGitInstructions false in a settings file drops both surfaces" {
    env.clearOverrides();
    defer env.clearOverrides();

    var ws = try Workspace.init(testing.allocator);
    defer ws.deinit(testing.allocator);
    try ws.writeProjectSettings("{\"includeGitInstructions\": false}");

    try testing.expectEqual(@as(?bool, false), settingValue(testing.allocator, ws.root));
    try testing.expectEqual(Decision.none, resolve(testing.allocator, ws.root, .{}));
}

test "includeGitInstructions true, or absent, keeps both surfaces" {
    env.clearOverrides();
    defer env.clearOverrides();

    var ws = try Workspace.init(testing.allocator);
    defer ws.deinit(testing.allocator);

    // Absent everywhere -> the documented default.
    try testing.expectEqual(@as(?bool, null), settingValue(testing.allocator, ws.root));
    try testing.expect(enabled(testing.allocator, ws.root));

    try ws.writeProjectSettings("{\"includeGitInstructions\": true}");
    try testing.expectEqual(@as(?bool, true), settingValue(testing.allocator, ws.root));
    try testing.expect(enabled(testing.allocator, ws.root));
}

test "the env variable takes precedence over the settings key in both directions" {
    env.clearOverrides();
    defer env.clearOverrides();

    var ws = try Workspace.init(testing.allocator);
    defer ws.deinit(testing.allocator);

    // The variable disables over a key that says include.
    try ws.writeProjectSettings("{\"includeGitInstructions\": true}");
    try env.setOverride(ENV_DISABLE, "1");
    try testing.expect(!enabled(testing.allocator, ws.root));

    // And a defined-falsy variable re-enables over a key that says exclude:
    // it "takes precedence over this key" whenever it is SET, not only when
    // it is set to 1.
    try ws.writeProjectSettings("{\"includeGitInstructions\": false}");
    try env.setOverride(ENV_DISABLE, "0");
    try testing.expect(enabled(testing.allocator, ws.root));

    // Unset again and the settings key decides on its own.
    env.clearOverrides();
    try env.setOverride("HOME", ws.root);
    try env.setOverride("XDG_CONFIG_HOME", "");
    try testing.expect(!enabled(testing.allocator, ws.root));
}

test "withoutWorkflowInstructions cuts the real Bash description's commit/PR half" {
    // The live invariant: this is the description the request actually
    // carries, so if its `# Git` heading is renamed or the commit/PR bullets
    // move elsewhere, the gate stops working and this fails instead of going
    // quiet.
    const desc = @import("../tools/tool_descriptions.zig").SHELL;
    try testing.expect(hasWorkflowInstructions(desc));

    const trimmed = withoutWorkflowInstructions(desc);
    try testing.expect(trimmed.len < desc.len);
    try testing.expect(std.mem.indexOf(u8, trimmed, "Co-Authored-By") == null);
    try testing.expect(std.mem.indexOf(u8, trimmed, "The last line of every pull request body") == null);
    try testing.expect(std.mem.indexOf(u8, trimmed, "only when the user asks") == null);
    try testing.expect(std.mem.indexOf(u8, trimmed, WORKFLOW_SECTION_HEADING) == null);

    // Everything the tool still needs survives the cut.
    try testing.expect(std.mem.indexOf(u8, trimmed, "Runs one bash command") != null);
    try testing.expect(std.mem.indexOf(u8, trimmed, "run_in_background") != null);
    try testing.expect(!std.mem.endsWith(u8, trimmed, "\n"));

    // Idempotent, and a description without the section is returned as-is.
    try testing.expectEqualStrings(trimmed, withoutWorkflowInstructions(trimmed));
    try testing.expect(!hasWorkflowInstructions(trimmed));
}

test "a mid-line '# Git' is not a heading" {
    const desc = "see the # Git section below\n";
    try testing.expect(!hasWorkflowInstructions(desc));
    try testing.expectEqualStrings(desc, withoutWorkflowInstructions(desc));
}

test "filterWorkflowInstructions rewrites only the schemas that carry the section" {
    const allocator = testing.allocator;
    const tool_schemas = @import("../tools/tool_schemas.zig");

    const schemas = [_]types.ToolSchema{
        .{ .name = "Bash", .description = "Run it.\n\n# Git\n- commit rules\n", .json_schema = "{}" },
        .{ .name = "Read", .description = "Read a file.", .json_schema = "{}" },
    };

    const filtered = (try filterWorkflowInstructions(allocator, &schemas)).?;
    defer tool_schemas.freeSchemas(allocator, filtered);

    try testing.expectEqual(@as(usize, 2), filtered.len);
    try testing.expectEqualStrings("Run it.", filtered[0].description);
    try testing.expectEqualStrings("Read a file.", filtered[1].description);

    // Nothing to strip -> no allocation at all.
    try testing.expect((try filterWorkflowInstructions(allocator, filtered)) == null);
}
