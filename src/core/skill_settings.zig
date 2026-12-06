//! settings.json keys that govern the skill surface: `skillOverrides`,
//! `disableSkillShellExecution` and `disableBundledSkills`.
//!
//! All three are documented keys with no home in `Config`. `skillOverrides` is a
//! per-skill map, not a scalar, and the code that needs it (`skills.list`, the
//! `/name` resolver) is reached from call sites that hold no `Config` at all;
//! `disableSkillShellExecution` is read inside `command_shell_refs.expand`,
//! which is likewise handed a body and a cwd and nothing else; and
//! `disableBundledSkills` is read inside `skills.appendBuiltinSkills`, which is
//! reached from the same `Config`-less call sites `skillOverrides` is. So all
//! three are read straight from the five settings sources here, the same way
//! `hook_exec_http.zig` reads `allowedHttpHookUrls` and `credential_helper.zig`
//! reads `apiKeyHelper`. `skillListingMaxDescChars` is the odd one out and does
//! live on `Config`: it is a plain integer and its only consumer
//! (`prompt_engine.build`) already has the config in hand.
//!
//! Precedence is `settings_sources.sourceOrder()` -- user, project, local,
//! flag, policy, with the LAST source that defines a key winning -- so a
//! managed/enterprise `disableSkillShellExecution: true` cannot be undone by a
//! project or user file. That is the point of the key: the docs call it "most
//! useful in managed settings, where users cannot override it".

const std = @import("std");
const env = @import("env.zig");
const settings_sources = @import("settings_sources.zig");
const skill_types = @import("skill_types.zig");

pub const DISABLE_BUNDLED_SKILLS_ENV = "CLAUDE_CODE_DISABLE_BUNDLED_SKILLS";
pub const DISABLE_BUNDLED_SKILLS_KEY = "disableBundledSkills";

/// Test-only seam for `disableBundledSkills`, the same shape (and for the same
/// reason) as `test_entries` below: `skills.list` runs in dozens of unit tests
/// and a developer's real `~/.claude/settings.json` must not be able to empty
/// the bundled set out from under one of them. `null` = "no source sets the
/// key", which is the documented default.
pub var test_disable_bundled_skills: ?bool = null;

/// `disableBundledSkills` / `CLAUDE_CODE_DISABLE_BUNDLED_SKILLS`: whether this
/// session ships the bundled skills at all.
///
/// settings-reference#disablebundledskills
/// (https://code.claude.com/docs/en/settings-reference#disablebundledskills):
/// "Turn off the skills and workflows included with Claude Code. Claude Code
/// removes bundled skills and workflows entirely, while built-in commands such
/// as `/init` stay typable but are hidden from the model", scope "Any file",
/// type `true`: "Claude Code removes bundled skills and workflows and hides
/// built-in commands such as `/init` from the model", and "Per-session
/// overrides:
/// `CLAUDE_CODE_DISABLE_BUNDLED_SKILLS` set to `1` turns bundled skills off
/// for one session; **whichever of the two turns them off, the other can't
/// turn them back on**".
///
/// env-vars (https://code.claude.com/docs/en/env-vars) carries the same three
/// clauses for the variable: "bundled skills and workflows are removed
/// entirely, while built-in commands like `/init` stay typable but are hidden
/// from the model. `/doctor` stays typable like the built-in commands; hide it
/// with `DISABLE_DOCTOR_COMMAND` instead. Skills from plugins,
/// `.claude/skills/`, and `.claude/commands/` are unaffected."
///
/// That last clause is why the env arm is an OR and not a precedence tier: a
/// truthy variable disables on its own, and no settings file -- including a
/// later-winning one -- can answer `false` over it. Between settings files the
/// ordinary `sourceOrder()` precedence applies (later source wins), because
/// the key carries no "managed settings can't be overridden" note of its own.
///
/// What this does NOT cover: `/doctor`. skills.md puts it beside the built-in
/// commands ("stays typable when `disableBundledSkills` is on") and gives it
/// its own switch -- see `core/doctor_command.zig`.
pub fn bundledSkillsDisabled(allocator: std.mem.Allocator, cwd: []const u8) bool {
    if (env.isEnvTruthy(DISABLE_BUNDLED_SKILLS_ENV)) return true;
    if (@import("builtin").is_test) return test_disable_bundled_skills orelse false;
    return settings_sources.mergedScalarBool(allocator, cwd, null, DISABLE_BUNDLED_SKILLS_KEY) orelse false;
}

/// `skillOverrides`, resolved into an owned name -> state table.
pub const Overrides = struct {
    pub const Entry = struct {
        /// Skill name as written in settings.json. Owned.
        name: []u8,
        state: skill_types.ListingVisibility,
    };

    entries: []Entry = &.{},

    pub fn deinit(self: *Overrides, allocator: std.mem.Allocator) void {
        for (self.entries) |e| allocator.free(e.name);
        if (self.entries.len > 0) allocator.free(self.entries);
        self.* = .{};
    }

    /// The state for `skill_name`, or `.on` when no entry names it.
    ///
    /// Matched case-insensitively, which is how `skills.findByName` matches a
    /// `/name` invocation: an entry that cannot be reached by the same spelling
    /// the user types would be a trap, not a stricter rule.
    pub fn stateFor(self: Overrides, skill_name: []const u8) skill_types.ListingVisibility {
        for (self.entries) |e| {
            if (std.ascii.eqlIgnoreCase(e.name, skill_name)) return e.state;
        }
        return .on;
    }
};

/// Test-only seam: the `skillOverrides` table `loadOverrides` reports in a test
/// build. Empty by default, which is what keeps a developer's real
/// `~/.claude/settings.json` out of the dozens of unit tests that call
/// `skills.list` (see `loadOverrides`). A test that needs a skill to arrive
/// through `list`/`findByName` already carrying a non-default state sets this
/// and resets it to `&.{}` in a `defer`.
///
/// BORROWED: the entries (and their names) stay owned by the test;
/// `loadOverrides` copies them into the owned table it returns, so the caller's
/// usual `deinit` is still correct.
pub var test_entries: []const Overrides.Entry = &.{};

/// Load `skillOverrides` from every enabled settings source. A malformed or
/// unreadable source is skipped; an entry whose value is not one of the four
/// documented states is skipped too, so the skill keeps its default `.on`
/// rather than being hidden by a typo. Never fails: an allocation failure
/// yields the empty table, i.e. no overrides.
///
/// Reads `test_entries` instead of the settings sources in a test build:
/// `skills.list` is called from dozens of unit tests, and a developer's real
/// `~/.claude/settings.json` must not be able to hide a skill out from under
/// one of them.
pub fn loadOverrides(allocator: std.mem.Allocator, cwd: []const u8) Overrides {
    if (@import("builtin").is_test) return copyEntries(allocator, test_entries);
    var list = std.array_list.Managed(Overrides.Entry).init(allocator);
    defer list.deinit();
    var ok = false;
    defer if (!ok) {
        for (list.items) |e| allocator.free(e.name);
    };

    for (settings_sources.sourceOrder()) |source| {
        var parsed = (settings_sources.readSource(allocator, cwd, source, null) catch null) orelse continue;
        defer parsed.deinit();
        // `getObject` already returns null for a missing key or a non-object
        // value, so a `"skillOverrides": "off"` typo is skipped, not iterated.
        const obj = settings_sources.getObject(parsed.value, "skillOverrides") orelse continue;
        var it = obj.object.iterator();
        while (it.next()) |kv| {
            if (kv.value_ptr.* != .string) continue;
            const state = skill_types.parseListingVisibility(kv.value_ptr.string) orelse continue;
            // A later source replaces an earlier source's entry for the same
            // name rather than appending beside it, so `stateFor`'s first-match
            // scan cannot return a shadowed value.
            var replaced = false;
            for (list.items) |*existing| {
                if (std.ascii.eqlIgnoreCase(existing.name, kv.key_ptr.*)) {
                    existing.state = state;
                    replaced = true;
                    break;
                }
            }
            if (replaced) continue;
            const name = allocator.dupe(u8, kv.key_ptr.*) catch continue;
            list.append(.{ .name = name, .state = state }) catch {
                allocator.free(name);
                continue;
            };
        }
    }

    const owned = list.toOwnedSlice() catch return .{};
    ok = true;
    return .{ .entries = owned };
}

/// Deep-copy a borrowed entry list into an owned `Overrides`. Used only by the
/// test seam above; an allocation failure yields the empty table, matching
/// `loadOverrides`'s never-fails contract.
fn copyEntries(allocator: std.mem.Allocator, entries: []const Overrides.Entry) Overrides {
    if (entries.len == 0) return .{};
    const out = allocator.alloc(Overrides.Entry, entries.len) catch return .{};
    var filled: usize = 0;
    for (entries, 0..) |e, i| {
        out[i] = .{
            .name = allocator.dupe(u8, e.name) catch break,
            .state = e.state,
        };
        filled += 1;
    }
    if (filled != entries.len) {
        for (out[0..filled]) |e| allocator.free(e.name);
        allocator.free(out);
        return .{};
    }
    return .{ .entries = out };
}

/// True when `disableSkillShellExecution` is set in any settings source (last
/// source in `sourceOrder()` wins). Absent means false: inline `` !`cmd` ``
/// expansion stays on, which is the documented default.
///
/// False in a test build, for the same reason `loadOverrides` returns an empty
/// table there: a unit test must not read the developer's own settings. The
/// expansion path takes the value through
/// `command_shell_refs.Options.shell_execution_disabled`, which tests set
/// explicitly.
pub fn shellExecutionDisabled(allocator: std.mem.Allocator, cwd: []const u8) bool {
    if (@import("builtin").is_test) return false;
    return settings_sources.mergedScalarBool(allocator, cwd, null, "disableSkillShellExecution") orelse false;
}

// ===========================================================================
// Tests
// ===========================================================================

const testing = std.testing;

test "parseListingVisibility accepts the four documented states and rejects others" {
    try testing.expectEqual(skill_types.ListingVisibility.on, skill_types.parseListingVisibility("on").?);
    try testing.expectEqual(skill_types.ListingVisibility.name_only, skill_types.parseListingVisibility("name-only").?);
    try testing.expectEqual(
        skill_types.ListingVisibility.user_invocable_only,
        skill_types.parseListingVisibility("user-invocable-only").?,
    );
    try testing.expectEqual(skill_types.ListingVisibility.off, skill_types.parseListingVisibility("off").?);
    // Case and surrounding whitespace do not matter.
    try testing.expectEqual(skill_types.ListingVisibility.name_only, skill_types.parseListingVisibility(" Name-Only ").?);
    // Anything else is skipped, so the skill keeps its default `.on`.
    try testing.expectEqual(@as(?skill_types.ListingVisibility, null), skill_types.parseListingVisibility("hidden"));
    try testing.expectEqual(@as(?skill_types.ListingVisibility, null), skill_types.parseListingVisibility("nameOnly"));
    try testing.expectEqual(@as(?skill_types.ListingVisibility, null), skill_types.parseListingVisibility("name_only"));
    try testing.expectEqual(@as(?skill_types.ListingVisibility, null), skill_types.parseListingVisibility(""));
}

test "ListingVisibility maps each state onto the documented audience table" {
    // "on": name and description to Claude, present in the `/` menu.
    try testing.expect(skill_types.ListingVisibility.on.listedToModel());
    try testing.expect(skill_types.ListingVisibility.on.showsDescription());
    try testing.expect(skill_types.ListingVisibility.on.listedToUser());
    // "name-only": listed to Claude, but without the description text.
    try testing.expect(skill_types.ListingVisibility.name_only.listedToModel());
    try testing.expect(!skill_types.ListingVisibility.name_only.showsDescription());
    try testing.expect(skill_types.ListingVisibility.name_only.listedToUser());
    // "user-invocable-only": hidden from Claude, still in the `/` menu.
    try testing.expect(!skill_types.ListingVisibility.user_invocable_only.listedToModel());
    try testing.expect(skill_types.ListingVisibility.user_invocable_only.listedToUser());
    // "off": hidden from both.
    try testing.expect(!skill_types.ListingVisibility.off.listedToModel());
    try testing.expect(!skill_types.ListingVisibility.off.listedToUser());
}

test "Overrides.stateFor is case-insensitive and defaults to on" {
    var name = "Legacy-Context".*;
    var entries = [_]Overrides.Entry{.{ .name = &name, .state = .name_only }};
    const ov = Overrides{ .entries = &entries };
    try testing.expectEqual(skill_types.ListingVisibility.name_only, ov.stateFor("legacy-context"));
    try testing.expectEqual(skill_types.ListingVisibility.name_only, ov.stateFor("LEGACY-CONTEXT"));
    try testing.expectEqual(skill_types.ListingVisibility.on, ov.stateFor("something-else"));
}
