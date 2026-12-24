//! Task 15 (hooks-13): session-scoped / frontmatter / skill hook registration.
//!
//! Settings.json hooks are read from disk every dispatch (see
//! `hooks.runConfiguredFromSources`). This module adds an *ephemeral, in-memory*
//! registry of `HookDef`s that augments those disk hooks for the lifetime of the
//! session: agent/skill frontmatter hooks and any programmatically-registered
//! hook end up here and are merged in at dispatch time alongside the snapshot
//! hooks.
//!
//! Reference: claude-code-main `sessionHooks.ts` (`addSessionHook`),
//! `registerFrontmatterHooks.ts` (agent/skill frontmatter; converts an agent's
//! `Stop` hook to `SubagentStop`), `registerSkillHooks.ts`.
//!
//! Scope of this port:
//!   - Only declarative `command` / `prompt` / `http` / `agent` defs are
//!     supported. Function/callback hooks (JS closures, `addFunctionHook`,
//!     `registerStructuredOutputEnforcement`) cannot be ported to a native binary
//!     (no embedded JS runtime) and are intentionally out of scope.
//!   - The registry is process-global and session-scoped: `clearSession()` /
//!     `resetForTest()` drop everything. Like `rt.io`, mutation is install-once
//!     discipline; tests reset it.
//!
//! Memory: each registered def's strings are duped into a private arena so the
//! stored `HookDef`s do not borrow from the caller's (possibly transient)
//! buffers. The arena is freed wholesale on `clearSession()`.

const std = @import("std");
const rt = @import("zcode_runtime");
const hook_config = @import("hook_config.zig");
const hook_event = @import("hook_event.zig");

pub const HookDef = hook_config.HookDef;

/// Which lifetime a registered def belongs to.
///
/// The registry is ONE flat list shared by every source, but their lifetimes
/// are not nested. An inline skill's frontmatter hooks are documented to
/// persist for the rest of the session; the active agent's hooks are dropped
/// when the user switches or clears the agent. A positional
/// `markCount`/`restoreCount` mark can only express a LIFO scope, so using one
/// for the agent silently unregistered every hook appended after the agent was
/// activated -- an inline skill's included, with no warning and no way to
/// notice. Defs with a non-LIFO lifetime therefore carry an owner tag and are
/// removed by identity (`removeOwner`) instead.
pub const Owner = struct {
    pub const Kind = enum { session, agent };

    kind: Kind = .session,
    /// Distinguishes one agent activation from the next, so a stale teardown
    /// cannot remove the hooks of the activation that replaced it.
    generation: u32 = 0,

    pub fn eql(a: Owner, b: Owner) bool {
        return a.kind == b.kind and a.generation == b.generation;
    }
};

/// Process-global session hook registry. Guarded by a mutex because frontmatter
/// loaders and the dispatch loop may touch it from different call sites.
pub const Registry = struct {
    arena: ?std.heap.ArenaAllocator = null,
    defs: std.ArrayList(HookDef) = .empty,
    /// Index-parallel to `defs`: `owners.items[i]` owns `defs.items[i]`. Kept
    /// as a side list rather than a `HookDef` field so the hook model stays
    /// the parsed-config shape that `hook_config` produces.
    owners: std.ArrayList(Owner) = .empty,
    /// Monotonic counter behind `nextAgentGeneration`.
    agent_generation: u32 = 0,
    mutex: std.Io.Mutex = .init,

    /// Lazily initialize the backing arena from `gpa` on first use.
    fn ensureArena(self: *Registry, gpa: std.mem.Allocator) *std.heap.ArenaAllocator {
        if (self.arena == null) self.arena = std.heap.ArenaAllocator.init(gpa);
        return &self.arena.?;
    }

    /// Register a declarative session hook. The def's strings are deep-copied
    /// into the registry's arena so the caller's buffers may be freed afterward.
    /// `gpa` is the long-lived allocator that backs the arena (use `rt.gpa` in
    /// production, `testing.allocator` in tests).
    pub fn add(self: *Registry, gpa: std.mem.Allocator, def: HookDef) !void {
        return self.addOwned(gpa, def, .{});
    }

    /// `add`, tagging the def with the lifetime that owns it. Use this (and
    /// `removeOwner`) for anything whose lifetime is not the rest of the
    /// session and not a strictly nested scope.
    pub fn addOwned(self: *Registry, gpa: std.mem.Allocator, def: HookDef, owner: Owner) !void {
        self.mutex.lockUncancelable(rt.io);
        defer self.mutex.unlock(rt.io);
        const a = self.ensureArena(gpa).allocator();
        const owned = try dupeDef(a, def);
        try self.defs.append(a, owned);
        // Append the owner only once the def is in, so a failed def append
        // cannot leave the two lists out of step.
        self.owners.append(a, owner) catch |err| {
            self.defs.items.len -= 1;
            return err;
        };
    }

    /// Hand out the next agent-activation generation. Each activation gets a
    /// fresh one so its teardown removes only its own defs.
    pub fn nextAgentGeneration(self: *Registry) u32 {
        self.mutex.lockUncancelable(rt.io);
        defer self.mutex.unlock(rt.io);
        self.agent_generation += 1;
        return self.agent_generation;
    }

    /// Drop every def tagged with `owner`, wherever it sits in the list,
    /// leaving every other def registered and in order. Returns how many were
    /// removed. The dropped defs' arena strings are not individually freed
    /// (the arena is reclaimed wholesale on `clearSession`).
    pub fn removeOwner(self: *Registry, owner: Owner) usize {
        self.mutex.lockUncancelable(rt.io);
        defer self.mutex.unlock(rt.io);
        var write: usize = 0;
        for (self.defs.items, self.owners.items) |def, own| {
            if (Owner.eql(own, owner)) continue;
            // `write` never runs ahead of the read index, so compacting in
            // place cannot clobber an entry that has not been read yet.
            self.defs.items[write] = def;
            self.owners.items[write] = own;
            write += 1;
        }
        const removed = self.defs.items.len - write;
        self.defs.items.len = write;
        self.owners.items.len = write;
        return removed;
    }

    /// Unregister ONE def that is already in the registry, by identity, and
    /// report whether it was found. This is how a `once: true` skill-frontmatter
    /// hook retires itself after its first successful run: "Claude Code removes
    /// the hook after its first successful run."
    ///
    /// Identity, not content: `body` is matched on its POINTER, which for a
    /// registered def is an arena address this registry itself handed out. Two
    /// skills can legitimately register the same command string, and a
    /// content-only match would let the one that ran retire the other one's
    /// copy. The remaining fields are compared by content as a cheap guard
    /// against a caller passing a def it never registered.
    ///
    /// The def's arena strings are NOT freed (the arena is reclaimed wholesale
    /// on `clearSession`), so a slice the caller is still holding -- including
    /// the one it passed in -- stays valid for the rest of the dispatch.
    ///
    /// Removal is ORDERED: the surviving hooks keep their declaration order,
    /// which is the order they fire in.
    pub fn retire(self: *Registry, def: HookDef) bool {
        self.mutex.lockUncancelable(rt.io);
        defer self.mutex.unlock(rt.io);
        for (self.defs.items, 0..) |cand, i| {
            if (cand.event != def.event) continue;
            if (cand.hook_type != def.hook_type) continue;
            if (cand.body.ptr != def.body.ptr or cand.body.len != def.body.len) continue;
            if (!std.mem.eql(u8, cand.matcher, def.matcher)) continue;
            if (!std.mem.eql(u8, cand.if_cond, def.if_cond)) continue;
            _ = self.defs.orderedRemove(i);
            _ = self.owners.orderedRemove(i);
            return true;
        }
        return false;
    }

    /// Borrowed view of every registered session hook. The dispatch loop filters
    /// by `def.event` itself (mirroring the disk-source path), so this returns
    /// the full set rather than a per-event allocation. Valid until the next
    /// `clearSession()` / `resetForTest()`.
    pub fn all(self: *Registry) []const HookDef {
        self.mutex.lockUncancelable(rt.io);
        defer self.mutex.unlock(rt.io);
        return self.defs.items;
    }

    /// Allocate a filtered copy of the registered hooks for `event`. The outer
    /// slice is owned by `out_allocator` and must be freed by the caller; the
    /// `HookDef` strings still borrow from the registry arena (valid until
    /// `clearSession`). Convenience for callers that prefer a pre-filtered list.
    pub fn list(self: *Registry, out_allocator: std.mem.Allocator, event: hook_event.Event) ![]HookDef {
        self.mutex.lockUncancelable(rt.io);
        defer self.mutex.unlock(rt.io);
        var out: std.ArrayList(HookDef) = .empty;
        errdefer out.deinit(out_allocator);
        for (self.defs.items) |d| {
            if (d.event == event) try out.append(out_allocator, d);
        }
        return out.toOwnedSlice(out_allocator);
    }

    /// Current registered-def count -- a restore mark for a STRICTLY NESTED
    /// scope (skills-11: a forked skill registers its frontmatter hooks, runs
    /// synchronously, then rolls back to this mark so the hooks do not outlive
    /// the skill). Taken under the mutex so it is consistent with concurrent
    /// `add`s.
    ///
    /// Not for a lifetime that can outlive something registered after it --
    /// `restoreCount` is a blunt truncation and would take the later
    /// registrations with it. Use `addOwned` / `removeOwner` for those.
    pub fn markCount(self: *Registry) usize {
        self.mutex.lockUncancelable(rt.io);
        defer self.mutex.unlock(rt.io);
        return self.defs.items.len;
    }

    /// Roll the registry back to a `markCount` mark, dropping every def appended
    /// since. The dropped defs' arena strings are not individually freed (the
    /// arena is reclaimed wholesale on `clearSession`); this only shrinks the
    /// dispatched-set so a bounded-scope batch (a forked skill's hooks) stops
    /// firing once the scope ends. A mark past the current length is a no-op.
    pub fn restoreCount(self: *Registry, mark: usize) void {
        self.mutex.lockUncancelable(rt.io);
        defer self.mutex.unlock(rt.io);
        if (mark < self.defs.items.len) {
            self.defs.items.len = mark;
            self.owners.items.len = mark;
        }
    }

    /// Drop every registered session hook and free the arena. Called at session
    /// teardown (and by `resetForTest`).
    pub fn clearSession(self: *Registry) void {
        self.mutex.lockUncancelable(rt.io);
        defer self.mutex.unlock(rt.io);
        self.defs = .empty;
        self.owners = .empty;
        if (self.arena) |*ar| {
            ar.deinit();
            self.arena = null;
        }
    }
};

/// Process-global instance. Mirrors `async_hook_registry.instance` and the
/// snapshot's process-global; same install-once discipline.
pub var instance: Registry = .{};

/// Deep-copy a `HookDef`'s strings into `a` so the stored def owns its memory.
fn dupeDef(a: std.mem.Allocator, def: HookDef) !HookDef {
    var env_vars: []const []const u8 = &.{};
    if (def.allowed_env_vars.len > 0) {
        const owned = try a.alloc([]const u8, def.allowed_env_vars.len);
        for (def.allowed_env_vars, 0..) |v, i| owned[i] = try a.dupe(u8, v);
        env_vars = owned;
    }
    var args: []const []const u8 = &.{};
    if (def.args.len > 0) {
        const owned = try a.alloc([]const u8, def.args.len);
        for (def.args, 0..) |v, i| owned[i] = try a.dupe(u8, v);
        args = owned;
    }
    return .{
        .event = def.event,
        .matcher = try a.dupe(u8, def.matcher),
        .hook_type = def.hook_type,
        .body = try a.dupe(u8, def.body),
        .model = try a.dupe(u8, def.model),
        .timeout_s = def.timeout_s,
        .once = def.once,
        .source = def.source,
        // Part of the def's dedup identity alongside `source`, so it is copied
        // here for the same reason every other field is: this list has already
        // silently downgraded a hook once by forgetting one. Empty for every
        // registration path that exists today -- a frontmatter hook is not a
        // plugin's -- but a copy that drops it would reintroduce the collision
        // `hooks.dedupSeen` uses it to avoid.
        .plugin_id = try a.dupe(u8, def.plugin_id),
        .is_async = def.is_async,
        .if_cond = try a.dupe(u8, def.if_cond),
        .shell = try a.dupe(u8, def.shell),
        .status_message = try a.dupe(u8, def.status_message),
        .async_rewake = def.async_rewake,
        .headers_json = try a.dupe(u8, def.headers_json),
        .allowed_env_vars = env_vars,
        // Fields the first version of this copy forgot, which silently
        // downgraded a frontmatter hook: exec-form `args` (so it was re-parsed
        // by a shell), the `mcp_tool` identity (so the def could not run at
        // all), `continueOnBlock`, `onFailure` and the inline-script marker.
        .args = args,
        .continue_on_block = def.continue_on_block,
        .mcp_server = try a.dupe(u8, def.mcp_server),
        .mcp_tool = try a.dupe(u8, def.mcp_tool),
        .mcp_input_json = try a.dupe(u8, def.mcp_input_json),
        .on_failure = def.on_failure,
        .script_inline = def.script_inline,
    };
}

/// What kind of frontmatter owner is registering hooks. Agents convert a `Stop`
/// hook into `SubagentStop` so a sub-agent's stop does not fire the top-level
/// Stop hooks (reference: registerFrontmatterHooks.ts). Skills register their
/// hooks verbatim.
pub const FrontmatterKind = enum { agent, skill };

/// Remap a frontmatter hook event for its owner. For agents, `Stop` becomes
/// `SubagentStop` (and `StopFailure` would likewise be a sub-agent stop); every
/// other event passes through unchanged. Skills pass everything through.
pub fn remapFrontmatterEvent(kind: FrontmatterKind, event: hook_event.Event) hook_event.Event {
    if (kind == .agent and event == .stop) return .subagent_stop;
    return event;
}

/// Register a batch of agent/skill frontmatter hooks as session hooks. Each def
/// is event-remapped per `kind` (agent `Stop` -> `SubagentStop`) and deep-copied
/// into the registry. The input `defs` slice and its strings may be freed by the
/// caller after this returns.
pub fn registerFrontmatter(gpa: std.mem.Allocator, kind: FrontmatterKind, defs: []const HookDef) !void {
    return registerFrontmatterOwned(gpa, kind, defs, .{});
}

/// `registerFrontmatter`, tagging every registered def with `owner` so the
/// batch can later be removed by identity rather than by position. The agent
/// path uses this: its hooks must come back out when the user switches or
/// clears the agent, which can happen long after an inline skill registered
/// session-lifetime hooks of its own.
pub fn registerFrontmatterOwned(
    gpa: std.mem.Allocator,
    kind: FrontmatterKind,
    defs: []const HookDef,
    owner: Owner,
) !void {
    for (defs) |def| {
        var remapped = def;
        remapped.event = remapFrontmatterEvent(kind, def.event);
        // Tag the declaration site. `hook_config.parse` cannot know it -- it is
        // handed a settings-shaped document either way -- and `once`'s
        // documented scope ("Only honored for hooks declared in skill
        // frontmatter; ignored in settings files and agent frontmatter") is
        // decided on exactly this distinction. See `hook_config.SourceKind`.
        remapped.source = switch (kind) {
            .agent => .agent_frontmatter,
            .skill => .skill_frontmatter,
        };
        try instance.addOwned(gpa, remapped, owner);
    }
}

/// Drop the process-global registry. Same install-once discipline as `rt.io`;
/// tests reset between cases so a leftover def cannot bleed across tests.
pub fn resetForTest() void {
    instance.clearSession();
}

const testing = std.testing;

test "session_hooks: add then all returns the registered def" {
    instance.clearSession();
    defer instance.clearSession();

    const def: HookDef = .{
        .event = .pre_tool_use,
        .matcher = "*",
        .hook_type = .command,
        .body = "echo SESSION_HOOK",
    };
    try instance.add(testing.allocator, def);

    const all = instance.all();
    try testing.expectEqual(@as(usize, 1), all.len);
    try testing.expectEqual(hook_event.Event.pre_tool_use, all[0].event);
    try testing.expectEqualStrings("echo SESSION_HOOK", all[0].body);
    try testing.expectEqualStrings("*", all[0].matcher);
}

test "session_hooks: stored def owns its strings (caller buffer can change)" {
    instance.clearSession();
    defer instance.clearSession();

    // Register from a mutable buffer, then scribble over it. The stored def must
    // not observe the change (proves the strings were deep-copied).
    var body_buf = [_]u8{ 'h', 'i' };
    const def: HookDef = .{
        .event = .stop,
        .hook_type = .command,
        .body = &body_buf,
    };
    try instance.add(testing.allocator, def);
    body_buf[0] = 'X';

    const all = instance.all();
    try testing.expectEqual(@as(usize, 1), all.len);
    try testing.expectEqualStrings("hi", all[0].body);
}

test "session_hooks: list filters by event" {
    instance.clearSession();
    defer instance.clearSession();

    try instance.add(testing.allocator, .{ .event = .pre_tool_use, .hook_type = .command, .body = "a" });
    try instance.add(testing.allocator, .{ .event = .stop, .hook_type = .command, .body = "b" });
    try instance.add(testing.allocator, .{ .event = .pre_tool_use, .hook_type = .command, .body = "c" });

    const pre = try instance.list(testing.allocator, .pre_tool_use);
    defer testing.allocator.free(pre);
    try testing.expectEqual(@as(usize, 2), pre.len);

    const stop = try instance.list(testing.allocator, .stop);
    defer testing.allocator.free(stop);
    try testing.expectEqual(@as(usize, 1), stop.len);
    try testing.expectEqualStrings("b", stop[0].body);
}

test "session_hooks: clearSession empties the registry" {
    instance.clearSession();
    defer instance.clearSession();

    try instance.add(testing.allocator, .{ .event = .pre_tool_use, .hook_type = .command, .body = "x" });
    try testing.expectEqual(@as(usize, 1), instance.all().len);
    instance.clearSession();
    try testing.expectEqual(@as(usize, 0), instance.all().len);
}

test "session_hooks: agent frontmatter Stop hook registers as SubagentStop" {
    instance.clearSession();
    defer instance.clearSession();

    // An agent frontmatter `Stop` hook must be remapped to `SubagentStop` so it
    // fires on the sub-agent's stop, not the top-level Stop (reference:
    // registerFrontmatterHooks.ts).
    const defs = [_]HookDef{
        .{ .event = .stop, .hook_type = .command, .body = "echo AGENT_STOP" },
        .{ .event = .pre_tool_use, .hook_type = .command, .body = "echo AGENT_PRE" },
    };
    try registerFrontmatter(testing.allocator, .agent, &defs);

    const all = instance.all();
    try testing.expectEqual(@as(usize, 2), all.len);

    // The Stop def became SubagentStop; the PreToolUse def is unchanged.
    var saw_subagent_stop = false;
    var saw_pre = false;
    for (all) |d| {
        if (d.event == .subagent_stop) saw_subagent_stop = true;
        if (d.event == .pre_tool_use) saw_pre = true;
        // No def should still carry the literal Stop event for an agent.
        try testing.expect(d.event != .stop);
    }
    try testing.expect(saw_subagent_stop);
    try testing.expect(saw_pre);
}

test "session_hooks: skill frontmatter Stop hook is NOT remapped" {
    instance.clearSession();
    defer instance.clearSession();

    const defs = [_]HookDef{
        .{ .event = .stop, .hook_type = .command, .body = "echo SKILL_STOP" },
    };
    try registerFrontmatter(testing.allocator, .skill, &defs);

    const all = instance.all();
    try testing.expectEqual(@as(usize, 1), all.len);
    // Skills register verbatim; Stop stays Stop.
    try testing.expectEqual(hook_event.Event.stop, all[0].event);
}

test "session_hooks: markCount + restoreCount bound a scoped batch (skills-11)" {
    instance.clearSession();
    defer instance.clearSession();

    // A pre-existing session hook that must survive a scoped rollback.
    try instance.add(testing.allocator, .{ .event = .pre_tool_use, .hook_type = .command, .body = "base" });
    const mark = instance.markCount();
    try testing.expectEqual(@as(usize, 1), mark);

    // A forked skill registers two hooks for its bounded lifetime.
    try registerFrontmatter(testing.allocator, .skill, &[_]HookDef{
        .{ .event = .pre_tool_use, .hook_type = .command, .body = "skillA" },
        .{ .event = .stop, .hook_type = .command, .body = "skillB" },
    });
    try testing.expectEqual(@as(usize, 3), instance.all().len);

    // Rolling back to the mark drops the skill's hooks but keeps the base hook.
    instance.restoreCount(mark);
    const after = instance.all();
    try testing.expectEqual(@as(usize, 1), after.len);
    try testing.expectEqualStrings("base", after[0].body);

    // A mark past the current length is a no-op (does not grow the list).
    instance.restoreCount(99);
    try testing.expectEqual(@as(usize, 1), instance.all().len);
}

test "session_hooks: agent teardown keeps a skill's session-lifetime hooks" {
    instance.clearSession();
    defer instance.clearSession();

    // The reported sequence: `/agent guard` (count 0 -> 1), then an inline
    // skill with `hooks:` frontmatter registers hooks that are documented to
    // persist for the rest of the session (count 1 -> 2), then `/agent` clear.
    // With an absolute mark of 0, clearing the agent truncated the list to 0
    // and took the skill's hook with it -- no warning, no way to notice.
    const gen = instance.nextAgentGeneration();
    const agent_owner: Owner = .{ .kind = .agent, .generation = gen };
    try registerFrontmatterOwned(testing.allocator, .agent, &[_]HookDef{
        .{ .event = .pre_tool_use, .hook_type = .command, .body = "agent-hook" },
    }, agent_owner);

    try registerFrontmatter(testing.allocator, .skill, &[_]HookDef{
        .{ .event = .pre_tool_use, .hook_type = .command, .body = "skill-hook" },
    });
    try testing.expectEqual(@as(usize, 2), instance.all().len);

    try testing.expectEqual(@as(usize, 1), instance.removeOwner(agent_owner));

    const after = instance.all();
    try testing.expectEqual(@as(usize, 1), after.len);
    try testing.expectEqualStrings("skill-hook", after[0].body);
}

test "session_hooks: removeOwner drops only the named generation, in order" {
    instance.clearSession();
    defer instance.clearSession();

    const first = Owner{ .kind = .agent, .generation = instance.nextAgentGeneration() };
    try registerFrontmatterOwned(testing.allocator, .agent, &[_]HookDef{
        .{ .event = .pre_tool_use, .hook_type = .command, .body = "a1" },
        .{ .event = .pre_tool_use, .hook_type = .command, .body = "a2" },
    }, first);
    try instance.add(testing.allocator, .{ .event = .pre_tool_use, .hook_type = .command, .body = "session" });

    const second = Owner{ .kind = .agent, .generation = instance.nextAgentGeneration() };
    try testing.expect(!Owner.eql(first, second));
    try registerFrontmatterOwned(testing.allocator, .agent, &[_]HookDef{
        .{ .event = .pre_tool_use, .hook_type = .command, .body = "b1" },
    }, second);

    // Tearing down the FIRST activation must not touch the second's hook, even
    // though the second was registered later -- the whole point of removing by
    // identity instead of by position.
    try testing.expectEqual(@as(usize, 2), instance.removeOwner(first));
    const after = instance.all();
    try testing.expectEqual(@as(usize, 2), after.len);
    try testing.expectEqualStrings("session", after[0].body);
    try testing.expectEqualStrings("b1", after[1].body);

    // A generation with nothing left removes nothing (an idempotent teardown).
    try testing.expectEqual(@as(usize, 0), instance.removeOwner(first));
    try testing.expectEqual(@as(usize, 2), instance.all().len);

    try testing.expectEqual(@as(usize, 1), instance.removeOwner(second));
    try testing.expectEqual(@as(usize, 1), instance.all().len);
}

test "session_hooks: registerFrontmatter tags the declaration site" {
    instance.clearSession();
    defer instance.clearSession();

    // `once`'s scope is decided on this tag and nothing else, so the two
    // frontmatter kinds must be distinguishable after registration even though
    // they share one registry.
    try registerFrontmatter(testing.allocator, .skill, &[_]HookDef{
        .{ .event = .pre_tool_use, .hook_type = .command, .body = "skill" },
    });
    try registerFrontmatter(testing.allocator, .agent, &[_]HookDef{
        .{ .event = .pre_tool_use, .hook_type = .command, .body = "agent" },
    });

    const all = instance.all();
    try testing.expectEqual(hook_config.SourceKind.skill_frontmatter, all[0].source);
    try testing.expectEqual(hook_config.SourceKind.agent_frontmatter, all[1].source);
}

test "session_hooks: retire drops one def by identity and keeps its twin" {
    instance.clearSession();
    defer instance.clearSession();

    // Two skills can register the same command string. A content-only match
    // would let the one that ran retire the other's copy, so `retire` keys on
    // the arena pointer the registry itself handed out.
    try registerFrontmatter(testing.allocator, .skill, &[_]HookDef{
        .{ .event = .pre_tool_use, .hook_type = .command, .body = "./tally.sh", .once = true },
    });
    try registerFrontmatter(testing.allocator, .skill, &[_]HookDef{
        .{ .event = .pre_tool_use, .hook_type = .command, .body = "./tally.sh", .once = true },
    });
    try instance.add(testing.allocator, .{ .event = .pre_tool_use, .hook_type = .command, .body = "keep" });
    try testing.expectEqual(@as(usize, 3), instance.all().len);

    const first = instance.all()[0];
    try testing.expect(instance.retire(first));

    const after = instance.all();
    try testing.expectEqual(@as(usize, 2), after.len);
    // The twin and the unrelated hook survive, in order.
    try testing.expectEqualStrings("./tally.sh", after[0].body);
    try testing.expectEqualStrings("keep", after[1].body);
    // The retired def's strings stay readable: `retire` does not free the
    // arena, so a dispatch still holding the def is not left dangling.
    try testing.expectEqualStrings("./tally.sh", first.body);

    // Retiring the same def again finds nothing (an idempotent second call).
    try testing.expect(!instance.retire(first));
    try testing.expectEqual(@as(usize, 2), instance.all().len);
}

test "session_hooks: retire refuses a def this registry never stored" {
    instance.clearSession();
    defer instance.clearSession();

    try registerFrontmatter(testing.allocator, .skill, &[_]HookDef{
        .{ .event = .pre_tool_use, .hook_type = .command, .body = "./tally.sh", .once = true },
    });
    // Same content, caller's own memory: not the def that was registered.
    try testing.expect(!instance.retire(.{
        .event = .pre_tool_use,
        .hook_type = .command,
        .body = "./tally.sh",
        .once = true,
    }));
    try testing.expectEqual(@as(usize, 1), instance.all().len);
}

test "remapFrontmatterEvent: agent Stop -> SubagentStop, others passthrough" {
    try testing.expectEqual(hook_event.Event.subagent_stop, remapFrontmatterEvent(.agent, .stop));
    try testing.expectEqual(hook_event.Event.pre_tool_use, remapFrontmatterEvent(.agent, .pre_tool_use));
    try testing.expectEqual(hook_event.Event.stop, remapFrontmatterEvent(.skill, .stop));
}
