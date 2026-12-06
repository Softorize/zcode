//! The skill / slash-command inventory a session PUBLISHES: the `skills` and
//! `slash_commands` arrays of the `system:init` stream-json event.
//!
//! SDKSystemMessage documents both as `string[]`, and a remote or SDK host
//! renders them before the first turn to know what it may offer. zcode gathered
//! neither: `sdk/headless.buildInitInfo` left both at `messages.InitInputs`'s
//! `&.{}` default, so every init event in every stream-json run published two
//! empty arrays -- and an empty array satisfies "is an array", which is all the
//! one scenario over these fields ever asked.
//!
//! The two arrays answer two different questions, which is why they are not
//! the same list:
//!
//!   * `skills` -- the skill inventory: what `/skills` would show and what the
//!     `Skill` tool can reach. Bundled, user, workspace, plugin and nested
//!     skills, minus anything `skillOverrides: off` hid.
//!   * `slash_commands` -- what a user can TYPE: the skills above (a
//!     user-invocable skill is reachable as `/<name>`), the custom commands
//!     from `.claude/commands/` and friends, and zcode's own built-in
//!     commands.
//!
//! So `skills` is a subset of `slash_commands` except for the model-only
//! skills, and the two documented switches that take entries away cut across
//! them differently -- which is the whole point of having both:
//!
//!   * `disableBundledSkills` / `CLAUDE_CODE_DISABLE_BUNDLED_SKILLS` empties
//!     the bundled half of `skills` (and with it their `/name` entries), and
//!     leaves the built-in commands, the custom commands and the project's own
//!     skills alone. Implemented where the bundled skills are registered
//!     (`core/skills.appendBuiltinSkills`), not here.
//!   * `DISABLE_DOCTOR_COMMAND` takes away exactly `doctor` and its `checkup`
//!     alias, from both arrays, and nothing else. See `core/doctor_command.zig`.
//!
//! Pure over its inputs apart from the discovery it delegates: the built-in
//! command names are PASSED IN (`cli/repl_help.builtin_slash_names` is the
//! live registry, derived at comptime from the same table `/help` renders), so
//! this module stays in `core/` without reaching up into `cli/`.

const std = @import("std");
const skills_mod = @import("skills.zig");
const commands_mod = @import("commands.zig");
const removed_commands = @import("removed_commands.zig");
const doctor_command = @import("doctor_command.zig");

/// Built-in commands that the reference publishes as bundled SKILLS and zcode
/// implements natively, so they belong in the `skills` array as well as in
/// `slash_commands`.
///
/// Exactly one entry today: `/doctor`. env-vars calls it "the `/doctor` setup
/// checkup skill", skills.md lists it first among the bundled skills, and
/// `DISABLE_DOCTOR_COMMAND` is documented to take it out of the session -- so a
/// host reading the inventory has to see it there. zcode answers `/doctor`
/// from a built-in handler (`repl_commands.runDoctorDiagnostics`) rather than
/// from a prompt template, which changes who runs the checkup but not whether
/// the session offers it, and `skills.appendBuiltinSkills` is therefore not
/// where it can come from.
///
/// It is NOT subject to `disableBundledSkills`: "`/doctor` stays typable like
/// the built-in commands; to hide it, set `DISABLE_DOCTOR_COMMAND` instead"
/// (settings-reference). Keeping it in this list rather than in
/// `bundled_skills.zig` is what makes that survival automatic.
pub const builtin_skill_names = [_][]const u8{"doctor"};

/// Options the caller already knows, rather than re-derived here.
pub const Options = struct {
    /// `--disable-slash-commands`: the dispatcher skips custom-command AND
    /// skill resolution entirely, so neither is reachable by name this
    /// session. Publishing them anyway would advertise an inventory the host
    /// cannot invoke.
    disable_slash_commands: bool = false,
};

/// Two sorted, de-duplicated, allocator-owned name lists. Free with `deinit`.
pub const Inventory = struct {
    skills: [][]u8 = &.{},
    slash_commands: [][]u8 = &.{},

    pub fn deinit(self: *Inventory, allocator: std.mem.Allocator) void {
        freeNames(allocator, self.skills);
        freeNames(allocator, self.slash_commands);
        self.* = .{};
    }
};

fn freeNames(allocator: std.mem.Allocator, names: [][]u8) void {
    for (names) |n| allocator.free(n);
    if (names.len > 0) allocator.free(names);
}

/// A small owned name set: de-duplicates case-insensitively (the same way
/// `/name` resolves) and sorts on the way out, so two sessions with the same
/// surface publish byte-identical arrays.
const NameSet = struct {
    items: std.array_list.Managed([]u8),

    fn init(allocator: std.mem.Allocator) NameSet {
        return .{ .items = std.array_list.Managed([]u8).init(allocator) };
    }

    fn deinit(self: *NameSet) void {
        for (self.items.items) |n| self.items.allocator.free(n);
        self.items.deinit();
    }

    fn has(self: NameSet, name: []const u8) bool {
        for (self.items.items) |existing| {
            if (std.ascii.eqlIgnoreCase(existing, name)) return true;
        }
        return false;
    }

    fn add(self: *NameSet, name: []const u8) !void {
        if (name.len == 0) return;
        if (self.has(name)) return;
        const owned = try self.items.allocator.dupe(u8, name);
        errdefer self.items.allocator.free(owned);
        try self.items.append(owned);
    }

    fn toOwnedSorted(self: *NameSet) ![][]u8 {
        const out = try self.items.toOwnedSlice();
        std.mem.sort([]u8, out, {}, struct {
            fn lessThan(_: void, a: []u8, b: []u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lessThan);
        return out;
    }
};

/// Strip a leading `/` so the built-in registry's `"/doctor"` and a skill's
/// bare `"doctor"` land on one spelling. The published arrays carry bare
/// names, which is what SDKSystemMessage's own examples show.
fn bare(name: []const u8) []const u8 {
    return if (name.len > 0 and name[0] == '/') name[1..] else name;
}

/// Gather both arrays for a session rooted at `cwd`.
///
/// `builtin_slash_names` is zcode's built-in command registry, each entry with
/// or without a leading `/`. A name the dispatcher treats as unrecognised
/// (`core/removed_commands.zig`) is dropped, because publishing a command that
/// answers "unknown command" is worse than publishing nothing.
///
/// Best-effort on discovery: a skills or commands walk that fails leaves that
/// half of the inventory empty rather than failing the init event, matching how
/// `buildInitInfo` treats a failed MCP or plugin listing.
pub fn collect(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    builtin_slash_names: []const []const u8,
    opts: Options,
) !Inventory {
    const doctor_hidden = doctor_command.hidden();

    var skill_names = NameSet.init(allocator);
    defer skill_names.deinit();
    var slash_names = NameSet.init(allocator);
    defer slash_names.deinit();

    for (builtin_skill_names) |name| {
        if (doctor_hidden and doctor_command.namesTheCheckup(name)) continue;
        try skill_names.add(name);
    }

    if (!opts.disable_slash_commands) {
        if (skills_mod.list(allocator, cwd)) |specs| {
            defer skills_mod.freeList(allocator, specs);
            for (specs) |spec| {
                // `skillOverrides: off` is "Listed to Claude: Hidden / In `/`
                // menu: Hidden", so it is hidden from the published inventory
                // too -- a host that rendered it would offer a skill the
                // `/name` resolver refuses.
                if (!spec.listing_visibility.listedToUser()) continue;
                if (doctor_hidden and doctor_command.namesTheCheckup(spec.name)) continue;
                try skill_names.add(spec.name);
                // A model-only skill (`user-invocable: false`) is part of the
                // skill inventory but is not something a user can type.
                if (spec.user_invocable) try slash_names.add(spec.name);
            }
        } else |_| {}

        if (commands_mod.list(allocator, cwd)) |cmds| {
            defer commands_mod.freeList(allocator, cmds);
            for (cmds) |cmd| {
                if (!cmd.user_invocable) continue;
                if (doctor_hidden and doctor_command.namesTheCheckup(cmd.name)) continue;
                try slash_names.add(cmd.name);
            }
        } else |_| {}
    }

    for (builtin_slash_names) |raw| {
        const name = bare(raw);
        if (name.len == 0) continue;
        // `isRemoved` wants the `/`-prefixed spelling it matches the
        // dispatcher with.
        var with_slash_buf: [128]u8 = undefined;
        if (name.len + 1 <= with_slash_buf.len) {
            with_slash_buf[0] = '/';
            @memcpy(with_slash_buf[1 .. name.len + 1], name);
            if (removed_commands.isRemoved(with_slash_buf[0 .. name.len + 1])) continue;
        }
        if (doctor_hidden and doctor_command.namesTheCheckup(name)) continue;
        try slash_names.add(name);
    }

    // Every published skill a user can type is a slash command too; the loop
    // above already added the typeable ones, so this only closes the gap for
    // the built-in skill entries.
    for (builtin_skill_names) |name| {
        if (doctor_hidden and doctor_command.namesTheCheckup(name)) continue;
        try slash_names.add(name);
    }

    const skills = try skill_names.toOwnedSorted();
    errdefer freeNames(allocator, skills);
    const slash = try slash_names.toOwnedSorted();
    return .{ .skills = skills, .slash_commands = slash };
}

const testing = std.testing;
const test_helpers = @import("test_helpers.zig");
const env = @import("env.zig");
const skill_settings = @import("skill_settings.zig");
const rt = @import("zcode_runtime");

fn contains(names: [][]u8, want: []const u8) bool {
    for (names) |n| {
        if (std.mem.eql(u8, n, want)) return true;
    }
    return false;
}

/// A tmp workspace holding one project skill, with HOME pinned inside it so a
/// developer's real `~/.claude/skills` cannot leak into the assertions.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    cwd: []u8,
    home: test_helpers.HomeOverride,

    fn init(allocator: std.mem.Allocator) !Fixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(rt.io, ".claude/skills/benchkept");
        try tmp.dir.writeFile(rt.io, .{
            .sub_path = ".claude/skills/benchkept/SKILL.md",
            .data =
            \\---
            \\name: benchkept
            \\description: A project skill that a bundled-skills lockdown leaves alone.
            \\---
            \\
            \\Reply with one short line.
            \\
            ,
        });
        const cwd = try test_helpers.tmpDirCwd(allocator, &tmp);
        errdefer allocator.free(cwd);
        const home = try test_helpers.HomeOverride.install(allocator, cwd);
        return .{ .tmp = tmp, .cwd = cwd, .home = home };
    }

    fn deinit(self: *Fixture, allocator: std.mem.Allocator) void {
        self.home.deinit();
        allocator.free(self.cwd);
        self.tmp.cleanup();
    }
};

test "collect: publishes the bundled skills, the project skill and the built-in commands" {
    const alloc = testing.allocator;
    defer env.clearOverrides();
    env.clearOverrides();

    var fx = try Fixture.init(alloc);
    defer fx.deinit(alloc);

    var inv = try collect(alloc, fx.cwd, &.{ "/doctor", "/help", "/clear" }, .{});
    defer inv.deinit(alloc);

    // The omission this module exists to fix: neither array may be empty.
    try testing.expect(inv.skills.len > 0);
    try testing.expect(inv.slash_commands.len > 0);

    try testing.expect(contains(inv.skills, "claude-api"));
    try testing.expect(contains(inv.skills, "benchkept"));
    try testing.expect(contains(inv.skills, "doctor"));

    try testing.expect(contains(inv.slash_commands, "claude-api"));
    try testing.expect(contains(inv.slash_commands, "benchkept"));
    try testing.expect(contains(inv.slash_commands, "doctor"));
    try testing.expect(contains(inv.slash_commands, "help"));
    try testing.expect(contains(inv.slash_commands, "clear"));

    // Sorted and de-duplicated: `doctor` arrives from the built-in skill list
    // AND from the built-in command registry, and is published once.
    var seen_doctor: usize = 0;
    for (inv.slash_commands) |n| {
        if (std.mem.eql(u8, n, "doctor")) seen_doctor += 1;
    }
    try testing.expectEqual(@as(usize, 1), seen_doctor);
    for (1..inv.slash_commands.len) |i| {
        try testing.expect(std.mem.lessThan(u8, inv.slash_commands[i - 1], inv.slash_commands[i]));
    }
    for (1..inv.skills.len) |i| {
        try testing.expect(std.mem.lessThan(u8, inv.skills[i - 1], inv.skills[i]));
    }
}

test "collect: disableBundledSkills drops the bundled skills, keeps the project skill and /doctor" {
    const alloc = testing.allocator;
    defer env.clearOverrides();
    env.clearOverrides();

    var fx = try Fixture.init(alloc);
    defer fx.deinit(alloc);

    skill_settings.test_disable_bundled_skills = true;
    defer skill_settings.test_disable_bundled_skills = null;

    var inv = try collect(alloc, fx.cwd, &.{ "/doctor", "/init" }, .{});
    defer inv.deinit(alloc);

    // "Claude Code removes bundled skills and workflows entirely".
    try testing.expect(!contains(inv.skills, "claude-api"));
    try testing.expect(!contains(inv.slash_commands, "claude-api"));
    // "Skills from plugins, `.claude/skills/`, and `.claude/commands/` are
    // unaffected."
    try testing.expect(contains(inv.skills, "benchkept"));
    try testing.expect(contains(inv.slash_commands, "benchkept"));
    // "`/doctor` stays typable like the built-in commands."
    try testing.expect(contains(inv.slash_commands, "doctor"));
    try testing.expect(contains(inv.skills, "doctor"));
    try testing.expect(contains(inv.slash_commands, "init"));
}

test "collect: the env arm disables bundled skills even against a settings false" {
    const alloc = testing.allocator;
    defer env.clearOverrides();
    env.clearOverrides();

    var fx = try Fixture.init(alloc);
    defer fx.deinit(alloc);

    // "whichever of the two turns them off, the other can't turn them back on".
    skill_settings.test_disable_bundled_skills = false;
    defer skill_settings.test_disable_bundled_skills = null;
    try env.setOverride(skill_settings.DISABLE_BUNDLED_SKILLS_ENV, "1");

    var inv = try collect(alloc, fx.cwd, &.{"/doctor"}, .{});
    defer inv.deinit(alloc);

    try testing.expect(!contains(inv.skills, "claude-api"));
    try testing.expect(contains(inv.skills, "benchkept"));
    try testing.expect(contains(inv.slash_commands, "doctor"));
}

test "collect: DISABLE_DOCTOR_COMMAND removes only the checkup, from both arrays" {
    const alloc = testing.allocator;
    defer env.clearOverrides();
    env.clearOverrides();

    var fx = try Fixture.init(alloc);
    defer fx.deinit(alloc);

    try env.setOverride(doctor_command.DISABLE_DOCTOR_ENV, "1");

    var inv = try collect(alloc, fx.cwd, &.{ "/doctor", "/checkup", "/skill-doctor", "/clear" }, .{});
    defer inv.deinit(alloc);

    try testing.expect(!contains(inv.skills, "doctor"));
    try testing.expect(!contains(inv.slash_commands, "doctor"));
    try testing.expect(!contains(inv.slash_commands, "checkup"));
    // Disjoint from the bundled-skills switch: a documented bundled skill
    // survives, and so does the differently-named report command.
    try testing.expect(contains(inv.skills, "claude-api"));
    try testing.expect(contains(inv.slash_commands, "skill-doctor"));
    try testing.expect(contains(inv.slash_commands, "clear"));
}

test "collect: a removed command is never published" {
    const alloc = testing.allocator;
    defer env.clearOverrides();
    env.clearOverrides();

    var fx = try Fixture.init(alloc);
    defer fx.deinit(alloc);

    var inv = try collect(alloc, fx.cwd, &.{ "/changelog", "/clear" }, .{});
    defer inv.deinit(alloc);

    // `/changelog` is on `core/removed_commands.zig`'s list, so the
    // dispatcher answers "unknown command" for it.
    try testing.expect(!contains(inv.slash_commands, "changelog"));
    try testing.expect(contains(inv.slash_commands, "clear"));
}

test "collect: --disable-slash-commands publishes no skills or custom commands" {
    const alloc = testing.allocator;
    defer env.clearOverrides();
    env.clearOverrides();

    var fx = try Fixture.init(alloc);
    defer fx.deinit(alloc);

    var inv = try collect(alloc, fx.cwd, &.{"/clear"}, .{ .disable_slash_commands = true });
    defer inv.deinit(alloc);

    try testing.expect(!contains(inv.skills, "claude-api"));
    try testing.expect(!contains(inv.skills, "benchkept"));
    try testing.expect(!contains(inv.slash_commands, "benchkept"));
    // Built-in commands are matched before the custom/skill fallthrough, so
    // the flag leaves them alone -- and `/doctor` is one of them.
    try testing.expect(contains(inv.slash_commands, "clear"));
    try testing.expect(contains(inv.skills, "doctor"));
}
