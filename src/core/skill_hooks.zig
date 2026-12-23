//! Registering a skill's or an agent's `hooks:` frontmatter as session hooks.
//!
//! "Hooks in skills and agents": a skill's `hooks:` block registers when you or
//! Claude invoke the skill. Both halves of that sentence matter, and they are
//! two different code paths in this tree:
//!
//!   * *Claude* invokes a skill through the `Skill` tool, in `agent_runtime`.
//!   * *You* invoke it as `/name` (or `/skill name`), which resolves through
//!     `core/slash_expansion.zig` -- in the REPL and in headless `-p` alike.
//!
//! The registration used to live only on the tool path, as a private method on
//! `AgentRuntime`. So a skill the MODEL invoked got its hooks and the same skill
//! the USER invoked got none: the body was rendered, `allowed-tools` was
//! granted, and the `hooks:` block was silently dropped. A `PreToolUse` guard a
//! skill author wrote to police their own skill therefore did not exist for the
//! invocation style the docs lead with.
//!
//! It lives here, as free functions over `session_hooks` + the trust gate, so
//! both paths register through one implementation rather than two that can
//! drift. Everything is best-effort: a malformed `hooks:` block leaves the
//! registry untouched instead of failing the invocation.

const std = @import("std");

const hook_config = @import("hook_config.zig");
const security = @import("security.zig");
const session_hooks = @import("session_hooks.zig");
const skill_types = @import("skill_types.zig");
const std_io = @import("std_io.zig");

/// Drop the EXECUTING frontmatter hooks (`command` / `script`) of a
/// workspace-scope definition that has not passed the content-fingerprint trust
/// gate, and return the rest.
///
/// A project `settings.json` hook must pass `security.isHookTrusted`
/// (hooks.zig), and so must a legacy workspace `.sh` hook -- but a workspace
/// `SKILL.md` or agent definition reached the same executor with no check at
/// all, so a vendored skill file was a shell command that ran the first time
/// the skill was invoked. Fingerprint trust is keyed on file content, so editing
/// the file revokes it until `zcode trust hook-allow`.
///
/// Non-executing types (`prompt`, `agent`, `http`, `mcp_tool`) keep
/// registering: they have their own gates (model call, egress allowlist,
/// configured MCP server) and blocking them would break skills that only ever
/// ask a question. Returns the input slice unchanged in the common (trusted, or
/// non-workspace) case; otherwise an owned filtered slice the caller frees;
/// null on allocation failure.
pub fn trustedFrontmatterDefs(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    defs: []const hook_config.HookDef,
    workspace_scope: bool,
    source_path: []const u8,
    kind: []const u8,
    name: []const u8,
) ?[]const hook_config.HookDef {
    if (!workspace_scope) return defs;
    if (security.isHookTrusted(allocator, cwd, source_path, "workspace") catch false) return defs;

    var kept = std.array_list.Managed(hook_config.HookDef).init(allocator);
    errdefer kept.deinit();
    var dropped: usize = 0;
    for (defs) |def| {
        switch (def.hook_type) {
            .command, .script => dropped += 1,
            else => kept.append(def) catch return null,
        }
    }
    if (dropped > 0) {
        std_io.stderrWriter().print(
            "zcode: security: ignoring {d} command hook(s) from the untrusted workspace {s} '{s}' ({s}); run `zcode trust hook-allow {s}` to trust this version.\n",
            .{ dropped, kind, name, source_path, source_path },
        ) catch {};
    }
    return kept.toOwnedSlice() catch null;
}

/// Register a skill's `hooks:` frontmatter as session hooks and return the
/// PRE-registration mark, so a bounded-scope caller (a forked skill) can roll
/// the registry back via `session_hooks.instance.restoreCount`. An inline
/// caller ignores the mark and leaves the hooks registered for the rest of the
/// session, matching how an inline skill mutates session state.
///
/// `gpa` backs the registry's arena and must outlive the session, so it is the
/// process allocator and not a turn-scoped one -- the registry is a
/// process-global whose strings have to stay valid until `clearSession`.
///
/// Skills register their events verbatim (only agents remap `Stop` ->
/// `SubagentStop`), and `session_hooks` tags them `.skill_frontmatter`, which is
/// what makes a `once: true` here the one `once` the docs honour.
pub fn registerSkillHooks(
    gpa: std.mem.Allocator,
    cwd: []const u8,
    spec: *const skill_types.SkillSpec,
) usize {
    const mark = session_hooks.instance.markCount();
    const settings = (skill_types.hooksSettingsJson(gpa, spec) catch return mark) orelse return mark;
    defer gpa.free(settings);

    var parsed = hook_config.parse(gpa, settings) catch return mark;
    defer parsed.deinit();
    if (parsed.defs.len == 0) return mark;

    // The registry deep-copies each def's strings, so `parsed` can be freed
    // immediately after.
    const defs = trustedFrontmatterDefs(
        gpa,
        cwd,
        parsed.defs,
        spec.scope == .workspace,
        spec.source_path,
        "skill",
        spec.name,
    ) orelse return mark;
    defer if (defs.ptr != parsed.defs.ptr) gpa.free(defs);
    if (defs.len == 0) return mark;
    session_hooks.registerFrontmatter(gpa, .skill, defs) catch return mark;
    return mark;
}

const testing = std.testing;
const rt = @import("zcode_runtime");

test "registerSkillHooks registers a skill's frontmatter hooks as skill-source defs" {
    rt.installForTest();
    session_hooks.resetForTest();
    defer session_hooks.resetForTest();

    // A borrowed, non-owning spec: nothing here is freed, and nothing in
    // `registerSkillHooks` keeps a reference past the call (the registry
    // deep-copies every def).
    var name_buf = "bench-once".*;
    var path_buf = "/tmp/bench-once/SKILL.md".*;
    var hooks_buf =
        \\{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"./tally.sh","once":true}]}]}
    .*;
    var spec = skill_types.restrictionView(&name_buf, &.{}, &.{});
    spec.scope = .user;
    spec.source_path = &path_buf;
    spec.hooks_json = &hooks_buf;

    _ = registerSkillHooks(rt.gpa, "/tmp", &spec);

    const all = session_hooks.instance.all();
    try testing.expectEqual(@as(usize, 1), all.len);
    try testing.expectEqualStrings("./tally.sh", all[0].body);
    try testing.expect(all[0].once);
    // The declaration site is what makes this `once` live: see
    // `hook_config.SourceKind`.
    try testing.expectEqual(hook_config.SourceKind.skill_frontmatter, all[0].source);
}
