const std = @import("std");
const rt = @import("zcode_runtime");
const commands_mod = @import("../core/commands.zig");
const skills_mod = @import("../core/skills.zig");
const shell_refs = @import("../core/command_shell_refs.zig");
const tool_error = @import("tool_error.zig");

pub fn askUserQuestion(allocator: std.mem.Allocator, question: []const u8, choices: []const u8) ![]u8 {
    if (choices.len == 0) return std.fmt.allocPrint(allocator, "user question: {s}", .{question});
    return std.fmt.allocPrint(allocator, "user question: {s}\nchoices: {s}", .{ question, choices });
}

pub fn skillAction(allocator: std.mem.Allocator, cwd: []const u8, action: []const u8, name: ?[]const u8, args: ?[]const u8) ![]u8 {
    if (std.mem.eql(u8, action, "list")) {
        return skills_mod.renderList(allocator, cwd);
    }

    if (std.mem.eql(u8, action, "read")) {
        const skill_name = name orelse return allocator.dupe(u8, "missing skill name");
        if (try hiddenFromModel(allocator, cwd, skill_name)) |refusal| return refusal;
        return skills_mod.renderDetail(allocator, cwd, skill_name);
    }

    if (std.mem.eql(u8, action, "run")) {
        const skill_name = name orelse return allocator.dupe(u8, "missing skill name");
        if (try hiddenFromModel(allocator, cwd, skill_name)) |refusal| return refusal;
        // `agent_runtime.tryExecuteSkillRun` intercepts the LEGACY
        // `{action:"run", name:"x"}` shape upstream (and threads the live
        // session id); the advertised reference contract `{skill:"x"}` carries
        // no `action`, so it arrives HERE instead -- which is why the gate
        // above has to be on this path and not only on that intercept. This
        // fallback has no session plumbing, so ${CLAUDE_SESSION_ID} renders
        // empty here (skills-03).
        //
        // A failed injected `!`cmd`` aborts the invocation -- "Claude never
        // sees the skill content for that invocation" -- so the abort message
        // becomes the tool result. Letting the error through instead would
        // reach the model as a bare `tool execution error:
        // InjectedCommandFailed`, which says nothing about which command
        // failed or why.
        var shell_failure: ?[]u8 = null;
        return skills_mod.renderRunFailable(allocator, cwd, skill_name, args orelse "", "", &shell_failure) catch |err| switch (err) {
            error.InjectedCommandFailed => shell_failure orelse
                try shell_refs.abortFallbackMessage(allocator, "skill", skill_name),
            else => return err,
        };
    }

    return allocator.dupe(u8, "unsupported skill action (use list|read|run)");
}

/// The refusal text for a skill the MODEL may not reach, or null when it may.
///
/// `skillAction` is the model's door to a skill and nothing else's -- the only
/// caller is `tools/tool_dispatch.handleSkill`, reached from
/// `agent_tools.executeToolCall` -- so the two "not for Claude" gates belong
/// here, on the path a real `Skill` call takes:
///
///   * settings.json `skillOverrides`, whose documented table makes both
///     `user-invocable-only` and `off` "Listed to Claude: Hidden". The listing
///     is not the enforcement: a model can name a skill it was never listed,
///     from a transcript, a repository file, or an earlier session.
///   * the `disable-model-invocation` frontmatter key, which says the same
///     thing from the skill's own file.
///
/// Both are also checked in `tryExecuteSkillRun`, which serves the legacy
/// `action=run` shape and additionally gates on the permission rules. Here the
/// gate is deliberately only about audience, so a refusal cannot depend on
/// which of the two tool-input spellings the model happened to emit.
///
/// `read` is gated as well as `run`: the detail view is the skill's body, so
/// leaving it open would hand over exactly what the refusal withholds.
///
/// The marker prefix is what makes the result an error `tool_result` rather
/// than prose the model may read as the skill's output
/// (`agent_tools.traceIsError` -> `tools/tool_error.isError`).
fn hiddenFromModel(allocator: std.mem.Allocator, cwd: []const u8, skill_name: []const u8) !?[]u8 {
    // A load failure is not an opinion: fall through and let the render call
    // report the real problem (`error.SkillNotFound` and friends).
    var spec = (skills_mod.findByName(allocator, cwd, skill_name) catch return null) orelse return null;
    defer spec.deinit(allocator);

    if (!spec.listing_visibility.listedToModel()) {
        return try std.fmt.allocPrint(
            allocator,
            "{s}\nSkill {s} cannot be used with the Skill tool due to the skillOverrides setting",
            .{ tool_error.marker, spec.name },
        );
    }
    if (spec.disable_model_invocation) {
        return try std.fmt.allocPrint(
            allocator,
            "{s}\nSkill {s} cannot be used with the Skill tool due to disable-model-invocation",
            .{ tool_error.marker, spec.name },
        );
    }
    return null;
}

pub fn commandAction(allocator: std.mem.Allocator, cwd: []const u8, action: []const u8, name: ?[]const u8, args: ?[]const u8) ![]u8 {
    if (std.mem.eql(u8, action, "list")) {
        return commands_mod.renderList(allocator, cwd);
    }
    if (std.mem.eql(u8, action, "read")) {
        const command_name = name orelse return allocator.dupe(u8, "missing command name");
        return commands_mod.renderDetail(allocator, cwd, command_name);
    }
    if (std.mem.eql(u8, action, "run")) {
        const command_name = name orelse return allocator.dupe(u8, "missing command name");
        // Same contract as `skillAction`'s `run` above, for the same reason: a
        // failed injected `!`cmd`` aborts the invocation, so the abort message
        // becomes the tool result. A bare `try` here reached the model as
        // `tool execution error: InjectedCommandFailed` -- exactly the outcome
        // the skill path's comment says must not happen, on the other half of
        // the same door.
        var shell_failure: ?[]u8 = null;
        return commands_mod.renderRunFailable(allocator, cwd, command_name, args orelse "", &shell_failure) catch |err| switch (err) {
            error.InjectedCommandFailed => shell_failure orelse
                try shell_refs.abortFallbackMessage(allocator, "command", command_name),
            else => return err,
        };
    }
    return allocator.dupe(u8, "unsupported command action (use list|read|run)");
}

pub fn enterPlanMode(allocator: std.mem.Allocator, cwd: []const u8) ![]u8 {
    _ = cwd;
    return allocator.dupe(u8, "planning mode requested");
}

pub fn exitPlanMode(allocator: std.mem.Allocator, cwd: []const u8) ![]u8 {
    _ = cwd;
    return allocator.dupe(u8, "plan approval requested");
}

const testing = std.testing;
test "askUserQuestion formats" {
    const alloc = testing.allocator;
    const r = try askUserQuestion(alloc, "Q?", "a,b");
    defer alloc.free(r);
    try testing.expect(std.mem.indexOf(u8, r, "Q?") != null);
}

test "commandAction run reports an injected command's failure instead of raising it at the model" {
    // The Command tool's `run` action is the model's door to a custom command,
    // and the body it renders can carry `!`cmd`` references. "A failed command
    // aborts the entire skill invocation ... Claude never sees the skill
    // content for that invocation." The abort therefore has to arrive as a
    // tool RESULT naming the failing command -- not as the error name, which
    // the model reads as `tool execution error: InjectedCommandFailed` and
    // cannot act on.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, ".zcode/commands");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/commands/doomed.md",
        .data = "---\ndescription: injects a failing command\nallowed-tools: Bash\n---\nBODY-MARKER-MISC status: !`exit 9`\n",
    });

    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(cwd);

    // Workspace-scope file: trust it so the content gate is not what stops the
    // command, with HOME pointed at a separate dir so the file stays
    // `.workspace` rather than becoming `.user`.
    try tmp.dir.createDirPath(rt.io, "home/.zcode");
    const home = try @import("../core/test_helpers.zig").tmpDirPath(alloc, &tmp, "home");
    defer alloc.free(home);
    const env_mod = @import("../core/env.zig");
    defer env_mod.clearOverrides();
    try env_mod.setOverride("HOME", home);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");
    {
        const abs = try std.fs.path.join(alloc, &.{ cwd, ".zcode/commands/doomed.md" });
        defer alloc.free(abs);
        const msg = try @import("../core/security.zig").allowHook(alloc, cwd, abs);
        alloc.free(msg);
    }

    const out = try commandAction(alloc, cwd, "run", "doomed", "");
    defer alloc.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "Shell command failed for pattern \"exit 9\"") != null);
    try testing.expect(std.mem.indexOf(u8, out, "exited 9") != null);
    try testing.expect(std.mem.indexOf(u8, out, "InjectedCommandFailed") == null);
    try testing.expect(std.mem.indexOf(u8, out, "BODY-MARKER-MISC") == null);
}

test "skillAction list delegates to skills module" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, ".zcode/skills/local-debug");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/skills/local-debug/SKILL.md",
        .data =
        \\# Local Debug
        \\
        \\Follow the local debug workflow.
        ,
    });

    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const rendered = try skillAction(testing.allocator, cwd, "list", null, null);
    defer testing.allocator.free(rendered);

    try testing.expect(std.mem.indexOf(u8, rendered, "local-debug") != null);
}

test "skillAction refuses a skill that is hidden from the model, on both spellings" {
    // The advertised Skill contract is `{skill:"x"}` with no `action`, which
    // `tool_dispatch.handleSkill` turns into action=run and sends HERE --
    // `agent_runtime.tryExecuteSkillRun` only intercepts the legacy
    // `{action:"run", name:"x"}` shape. A gate that lived only on the intercept
    // was a gate the real tool call walked straight past.
    const alloc = testing.allocator;
    const skill_settings = @import("../core/skill_settings.zig");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, ".zcode/skills/hidden-skill");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/skills/hidden-skill/SKILL.md",
        .data = "---\nname: hidden-skill\ndescription: hidden from the model\n---\nHIDDEN-BODY-MISC is the body.\n",
    });
    try tmp.dir.createDirPath(rt.io, ".zcode/skills/model-only-off");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/skills/model-only-off/SKILL.md",
        .data = "---\nname: model-only-off\ndescription: author said no\ndisable-model-invocation: true\n---\nFRONTMATTER-BODY-MISC is the body.\n",
    });

    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(cwd);

    // The frontmatter gate needs no settings at all.
    {
        const out = try skillAction(alloc, cwd, "run", "model-only-off", "");
        defer alloc.free(out);
        try testing.expect(tool_error.isError(out));
        try testing.expect(std.mem.indexOf(u8, out, "disable-model-invocation") != null);
        try testing.expect(std.mem.indexOf(u8, out, "FRONTMATTER-BODY-MISC") == null);
    }

    var hidden_name = "hidden-skill".*;
    var entries = [_]skill_settings.Overrides.Entry{.{ .name = &hidden_name, .state = .user_invocable_only }};
    skill_settings.test_entries = &entries;
    defer skill_settings.test_entries = &.{};

    // `run`: the body never reaches the model.
    {
        const out = try skillAction(alloc, cwd, "run", "hidden-skill", "");
        defer alloc.free(out);
        try testing.expect(tool_error.isError(out));
        try testing.expect(std.mem.indexOf(u8, out, "skillOverrides") != null);
        try testing.expect(std.mem.indexOf(u8, out, "HIDDEN-BODY-MISC") == null);
    }

    // `read`: the detail view IS the body, so it is refused the same way.
    {
        const out = try skillAction(alloc, cwd, "read", "hidden-skill", null);
        defer alloc.free(out);
        try testing.expect(tool_error.isError(out));
        try testing.expect(std.mem.indexOf(u8, out, "HIDDEN-BODY-MISC") == null);
    }

    // Without the override the same call runs, so this pins the gate and not a
    // broken skill fixture.
    skill_settings.test_entries = &.{};
    {
        const out = try skillAction(alloc, cwd, "run", "hidden-skill", "");
        defer alloc.free(out);
        try testing.expect(!tool_error.isError(out));
        try testing.expect(std.mem.indexOf(u8, out, "HIDDEN-BODY-MISC") != null);
    }
}
