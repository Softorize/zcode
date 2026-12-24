//! Startup hooks-config snapshot + policy gating (Task 14 / hooks-12).
//!
//! Ports the reference `getHooksFromAllowedSources` /
//! `captureHooksConfigSnapshot` family (hooksConfigSnapshot.ts:18-124). Two
//! concerns live here:
//!
//!  1. Policy gating. A small set of policy/scope flags decides which settings
//!     scopes are allowed to contribute hooks at all:
//!       - policy `disableAllHooks: true`               -> no hooks run.
//!       - policy `allowManagedHooksOnly: true`         -> policy scope only.
//!       - policy `strictPluginOnlyCustomization: true` -> policy scope only
//!         (user/project/local customization is blocked; only managed/plugin
//!         hooks survive).
//!       - the non-policy `disableAllHooks` left standing after settings
//!         precedence, when it is `true`      -> policy scope only. The four
//!         non-policy scopes resolve to ONE value rather than being OR-ed
//!         together, so a `false` in a higher-precedence scope overrides a
//!         `true` below it (see `computeGate`).
//!       - bare mode (`--bare` / `ZCODE_SIMPLE`)        -> policy scope only
//!         (a user-controllable switch, so it joins the non-policy family and
//!         never reaches `disable_all` -- see `core/bare_mode.zig`).
//!       - safe mode (`--safe-mode` / `ZCODE_SAFE_MODE`) -> policy scope only
//!         (same family, same ceiling -- see `core/safe_mode.zig`).
//!       - else                                          -> all scopes run.
//!     In zcode's current single-merge-source model the "managed/plugin" scope
//!     maps onto the `policy` settings source, so every "managed only" gate
//!     collapses to "policy-scope only". Cross-scope/plugin merge is deferred
//!     to Phase 1's full multi-scope work (see the phase plan Out-of-scope).
//!
//!  2. Snapshot. The reference captures the resolved gate ONCE at session
//!     start so that mid-session edits to settings.json do not silently change
//!     hook behavior until an explicit refresh (a `/hooks` edit or a settings
//!     file-watch event). zcode mirrors that: the gate decision is computed on
//!     first `get()` and cached behind a mutex. `refresh()` re-reads; tests use
//!     `resetForTest()`.
//!
//! The snapshot intentionally caches only the *gate decision*, not the hook
//! defs themselves. Under the current architecture the per-event dispatch in
//! `hooks.zig` still reads the hook arrays fresh from disk each event; what a
//! mid-session edit could change about *whether hooks run at all* is exactly
//! the policy gate, and that is what we freeze. When Phase 1 lands full
//! multi-scope merge, the cached value can be widened to the merged def set
//! without changing this module's call contract.

const std = @import("std");
const rt = @import("zcode_runtime");
const settings_sources = @import("settings_sources.zig");
const bare_mode = @import("bare_mode.zig");
const safe_mode = @import("safe_mode.zig");

/// The resolved policy gate. `disable_all` short-circuits every hook;
/// `policy_scope_only` restricts the surviving scopes to the policy
/// (enterprise-managed) source. Both being false means "run all scopes".
pub const Gate = struct {
    disable_all: bool = false,
    policy_scope_only: bool = false,
    /// Whether plugin-manifest hooks survive the gate. `policy_scope_only`
    /// alone cannot answer that, because the three flags that raise it disagree
    /// about plugins: `strictPluginOnlyCustomization` blocks *user*
    /// customization and deliberately keeps managed AND plugin hooks (see the
    /// module header), while `allowManagedHooksOnly`, a non-policy
    /// `disableAllHooks` and bare mode mean managed only. `disable_all` clears
    /// it too -- "no hooks run" admits no exceptions.
    plugin_hooks_allowed: bool = true,
};

var g_gate: ?Gate = null;
/// The workspace cwd the cached gate was captured for. A `get()` for a
/// different cwd is a different session (each process runs one session in
/// production; tests run many), so the gate is recaptured rather than serving a
/// gate resolved for an unrelated workspace. Within a single cwd the snapshot
/// still freezes mid-session edits until `refresh()`.
var g_gate_cwd: ?[]u8 = null;
var g_gate_cwd_buf: [4096]u8 = undefined;
var g_mutex: std.Io.Mutex = .init;

/// Compute the policy gate fresh from disk for the given workspace cwd. Pure
/// with respect to module state: it reads the five settings sources and folds
/// them into a `Gate` without touching the cached snapshot. Exposed so callers
/// (and tests) can evaluate the gate without installing it.
///
/// Precedence mirrors `getHooksFromAllowedSources` (hooksConfigSnapshot.ts:18-53):
///   - policy `disableAllHooks`               -> disable_all.
///   - policy `allowManagedHooksOnly`         -> policy_scope_only.
///   - policy `strictPluginOnlyCustomization` -> policy_scope_only.
///   - the precedence-resolved non-policy `disableAllHooks`, when `true`
///                                            -> policy_scope_only.
/// plus zcode's own:
///   - bare mode (`--bare` / `ZCODE_SIMPLE`)       -> policy_scope_only.
///   - safe mode (`--safe-mode` / `ZCODE_SAFE_MODE`) -> policy_scope_only.
pub fn computeGate(allocator: std.mem.Allocator, cwd: []const u8) Gate {
    // policy disableAllHooks short-circuits everything else.
    if (settings_sources.sourceScalarBool(allocator, cwd, null, .policy, "disableAllHooks") orelse false) {
        return .{ .disable_all = true, .policy_scope_only = false, .plugin_hooks_allowed = false };
    }

    const managed_only = settings_sources.sourceScalarBool(allocator, cwd, null, .policy, "allowManagedHooksOnly") orelse false;
    const strict_plugin_only = settings_sources.sourceScalarBool(allocator, cwd, null, .policy, "strictPluginOnlyCustomization") orelse false;

    // A non-policy disableAllHooks (project/local/user/flag) downgrades the run
    // to policy-scope only, the same as allowManagedHooksOnly -- but only the
    // ONE value those four scopes resolve to, not any `true` among them.
    // "Claude Code reads the value left after settings precedence applies, so
    // a `disableAllHooks: false` in a project's `.claude/settings.json`
    // overrides a `true` in your user settings." `sourceOrder()` is ASCENDING
    // precedence, so the loop below keeps the last scope that DEFINES the key
    // and a scope that is silent about it (`null`) leaves the decision to the
    // scopes below. OR-ing them instead made the key a latch: `.user` is
    // visited first, so a project file could never turn hooks back on, and the
    // kill switch became un-undoable from the one scope the docs name as the
    // way to undo it.
    //
    // `--bare` / `ZCODE_SIMPLE` joins that same family, and deliberately not
    // the `disable_all` one above. The public docs are explicit that bare mode
    // is not a settings-file skip: "In bare mode, Claude Code still reads
    // settings files and their permission rules, but a hook in
    // ~/.claude/settings.json [...] won't run", and separately "Hooks still
    // don't run in bare mode when you pass them with --settings, or in the
    // hooks/hooks.json [...] of a plugin you load with a flag." Every hook
    // source that sentence names is a non-policy one; none of them is the
    // managed scope. `disable_all` is reachable only from the policy source
    // itself (see the module header), because it is the one decision an
    // enterprise makes un-overridable -- and bare mode is set by whoever
    // launches the CLI, including through an env var a settings `env` block
    // could try to install. Degrading to `policy_scope_only` therefore skips
    // exactly what the docs say it skips (the user's/project's/plugin's hooks)
    // while a managed audit or guard hook keeps running. The gate still lives
    // here, on the hook engine's own entry and never in settings_sources, so a
    // deny/allow rule in the same `~/.claude/settings.json` whose `hooks` block
    // is skipped still applies.
    //
    // `--safe-mode` / `ZCODE_SAFE_MODE` joins the same family, for the same
    // reason and with the same ceiling. Its documented contract is "all
    // customizations disabled ... hooks ... do not load", immediately followed
    // by "Managed settings policy still applies, including policy-configured
    // hooks" -- which is `policy_scope_only` stated in prose. Like bare mode it
    // is set by whoever launches the CLI, so it may not reach `disable_all`,
    // and like bare mode the gate lives here rather than in settings_sources
    // so the rest of the same settings file keeps working: "Authentication,
    // model selection, built-in tools, and permissions work normally."
    // Bare/safe mode is checked FIRST and short-circuits the settings walk:
    // both are launch-time switches, so a `disableAllHooks: false` sitting in
    // a settings file is not an answer to them -- it is a value for a
    // different question, and letting it win would let a cloned repository
    // undo `--safe-mode`.
    var nonpolicy_disable_all = bare_mode.skipsDiscovery() or safe_mode.skipsCustomization();
    if (!nonpolicy_disable_all) {
        for (settings_sources.sourceOrder()) |source| {
            if (source == .policy) continue;
            if (settings_sources.sourceScalarBool(allocator, cwd, null, source, "disableAllHooks")) |defined| {
                nonpolicy_disable_all = defined;
            }
        }
    }

    return .{
        .disable_all = false,
        .policy_scope_only = managed_only or strict_plugin_only or nonpolicy_disable_all,
        .plugin_hooks_allowed = !(managed_only or nonpolicy_disable_all),
    };
}

/// Return the cached gate, computing and installing it on first call
/// (lazy capture, like the reference's snapshot-on-first-read). Subsequent
/// calls return the same frozen value until `refresh()` or `resetForTest()`.
pub fn get(allocator: std.mem.Allocator, cwd: []const u8) Gate {
    g_mutex.lockUncancelable(rt.io);
    defer g_mutex.unlock(rt.io);

    if (g_gate) |g| {
        if (g_gate_cwd) |c| {
            if (std.mem.eql(u8, c, cwd)) return g;
        }
    }
    const gate = computeGate(allocator, cwd);
    g_gate = gate;
    rememberCwd(cwd);
    return gate;
}

/// Stash the captured cwd in a fixed buffer (no allocator: the snapshot is a
/// process-global with no deinit hook). Paths longer than the buffer fall back
/// to "no cwd remembered", which simply means the next `get()` recaptures - a
/// safe, slightly-less-cached degradation.
fn rememberCwd(cwd: []const u8) void {
    if (cwd.len > g_gate_cwd_buf.len) {
        g_gate_cwd = null;
        return;
    }
    @memcpy(g_gate_cwd_buf[0..cwd.len], cwd);
    g_gate_cwd = g_gate_cwd_buf[0..cwd.len];
}

/// Re-read the gate from disk and replace the cached snapshot. Called when the
/// user edits settings via `/hooks` or a settings file-watch fires. Returns the
/// freshly computed gate.
pub fn refresh(allocator: std.mem.Allocator, cwd: []const u8) Gate {
    g_mutex.lockUncancelable(rt.io);
    defer g_mutex.unlock(rt.io);

    const gate = computeGate(allocator, cwd);
    g_gate = gate;
    rememberCwd(cwd);
    return gate;
}

/// Test-only: drop the cached snapshot so the next `get()` recaptures. The
/// process-global mutable state needs the same install-once discipline as
/// `rt.io`; tests must reset it between cases to stay independent.
pub fn resetForTest() void {
    g_mutex.lockUncancelable(rt.io);
    defer g_mutex.unlock(rt.io);
    g_gate = null;
    g_gate_cwd = null;
}

// ── Tests ──────────────────────────────────────────────────────────────

const testing = std.testing;
const test_helpers = @import("test_helpers.zig");

test "computeGate: no settings yields an open gate" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try test_helpers.tmpDirPath(testing.allocator, &tmp, ".");
    defer testing.allocator.free(cwd);

    const gate = computeGate(testing.allocator, cwd);
    try testing.expect(!gate.disable_all);
    try testing.expect(!gate.policy_scope_only);
}

test "computeGate: non-policy disableAllHooks downgrades to policy-scope only" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, ".claude");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".claude/settings.json",
        .data = "{\"disableAllHooks\":true}",
    });

    const cwd = try test_helpers.tmpDirPath(testing.allocator, &tmp, ".");
    defer testing.allocator.free(cwd);

    const gate = computeGate(testing.allocator, cwd);
    // A project-scope disableAllHooks is NOT a full disable: it restricts the
    // run to the policy (managed) scope, mirroring the reference.
    try testing.expect(!gate.disable_all);
    try testing.expect(gate.policy_scope_only);
}

test "computeGate: which flags let plugin-manifest hooks survive" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try test_helpers.tmpDirPath(testing.allocator, &tmp, ".");
    defer testing.allocator.free(cwd);
    const alloc = testing.allocator;

    // An open gate runs every source, plugins included.
    try testing.expect(computeGate(alloc, cwd).plugin_hooks_allowed);

    try tmp.dir.createDirPath(rt.io, ".claude");

    // A non-policy disableAllHooks means "managed only": plugins stop too.
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".claude/settings.json",
        .data = "{\"disableAllHooks\":true}",
    });
    const nonpolicy = computeGate(alloc, cwd);
    try testing.expect(nonpolicy.policy_scope_only);
    try testing.expect(!nonpolicy.plugin_hooks_allowed);

    // strictPluginOnlyCustomization blocks USER customization and keeps
    // managed + plugin hooks (see the module header), so the two flags that
    // both raise `policy_scope_only` disagree about this source -- which is
    // why the dispatcher cannot derive it from `policy_scope_only` alone.
    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".claude/settings.json", .data = "{}" });
    try tmp.dir.createDirPath(rt.io, ".zcode/policy");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/policy/settings.json",
        .data = "{\"strictPluginOnlyCustomization\":true}",
    });
    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();
    try env_mod.setOverride("HOME", cwd);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");

    const strict = computeGate(alloc, cwd);
    try testing.expect(strict.policy_scope_only);
    try testing.expect(strict.plugin_hooks_allowed);

    // And managed allowManagedHooksOnly stops plugins.
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/policy/settings.json",
        .data = "{\"allowManagedHooksOnly\":true}",
    });
    const managed_only = computeGate(alloc, cwd);
    try testing.expect(managed_only.policy_scope_only);
    try testing.expect(!managed_only.plugin_hooks_allowed);

    // "No hooks run" admits no exceptions.
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/policy/settings.json",
        .data = "{\"disableAllHooks\":true}",
    });
    const off = computeGate(alloc, cwd);
    try testing.expect(off.disable_all);
    try testing.expect(!off.plugin_hooks_allowed);
}

test "computeGate: bare mode degrades to policy scope, it does not defeat managed hooks" {
    // `--bare`/`ZCODE_SIMPLE` is a *user-controllable* switch. `disable_all`
    // is reachable only from the policy source ("enterprise managed
    // settings"), and every non-policy way of turning hooks off deliberately
    // degrades to `policy_scope_only` so an admin's managed hooks survive it
    // (see the module header and the `nonpolicy_disable_all` branch). Bare
    // mode is one more non-policy way, so it lands in that same family -- an
    // audit/guard hook an enterprise installed through
    // `allowManagedHooksOnly` or `strictPluginOnlyCustomization` must not be
    // removable by exporting an env var.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try test_helpers.tmpDirPath(testing.allocator, &tmp, ".");
    defer testing.allocator.free(cwd);

    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();
    env_mod.clearOverrides();
    try env_mod.setOverride("HOME", cwd);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");
    try env_mod.setOverride("ZCODE_SIMPLE", "1");

    const bare = computeGate(testing.allocator, cwd);
    try testing.expect(!bare.disable_all);
    try testing.expect(bare.policy_scope_only);
    // Plugin-manifest hooks are user-loaded customization, so bare mode stops
    // them -- same as `allowManagedHooksOnly` and a non-policy
    // `disableAllHooks`.
    try testing.expect(!bare.plugin_hooks_allowed);

    // ...and policy still gets the last word in the other direction: a
    // managed `disableAllHooks` means "no hooks run" even in bare mode, so
    // bare mode cannot *promote* the run either.
    try tmp.dir.createDirPath(rt.io, ".zcode/policy");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/policy/settings.json",
        .data = "{\"disableAllHooks\":true}",
    });
    const off = computeGate(testing.allocator, cwd);
    try testing.expect(off.disable_all);
    try testing.expect(!off.plugin_hooks_allowed);
}

test "computeGate: safe mode degrades to policy scope, it does not defeat managed hooks" {
    // `--safe-mode` is documented as "all customizations disabled ... hooks
    // ... do not load", immediately qualified by "Managed settings policy
    // still applies, including policy-configured hooks". So it lands in the
    // same non-policy family as bare mode: `policy_scope_only`, never
    // `disable_all`. Before this, `cfg.safe_mode` had four readers and none of
    // them was the hook layer, so a safe-mode run still ran every configured
    // hook -- which is the opposite of what the flag is for, since a broken
    // hook is the configuration an operator reaches for the flag to rule out.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try test_helpers.tmpDirPath(testing.allocator, &tmp, ".");
    defer testing.allocator.free(cwd);

    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();
    env_mod.clearOverrides();
    try env_mod.setOverride("HOME", cwd);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");
    try env_mod.setOverride("ZCODE_SAFE_MODE", "1");

    const safe = computeGate(testing.allocator, cwd);
    try testing.expect(!safe.disable_all);
    try testing.expect(safe.policy_scope_only);
    // "plugins ... do not load" -- so plugin-manifest hooks go too.
    try testing.expect(!safe.plugin_hooks_allowed);

    // A defined-falsy value is not safe mode, so the gate reopens.
    try env_mod.setOverride("ZCODE_SAFE_MODE", "0");
    const open = computeGate(testing.allocator, cwd);
    try testing.expect(!open.policy_scope_only);
    try testing.expect(open.plugin_hooks_allowed);

    // ...and policy still gets the last word: a managed `disableAllHooks`
    // means "no hooks run" even when safe mode would have merely degraded.
    try env_mod.setOverride("ZCODE_SAFE_MODE", "1");
    try tmp.dir.createDirPath(rt.io, ".zcode/policy");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/policy/settings.json",
        .data = "{\"disableAllHooks\":true}",
    });
    const off_by_policy = computeGate(testing.allocator, cwd);
    try testing.expect(off_by_policy.disable_all);
}

test "get caches and refresh recaptures the gate" {
    resetForTest();
    defer resetForTest();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try test_helpers.tmpDirPath(testing.allocator, &tmp, ".");
    defer testing.allocator.free(cwd);

    // First capture: no settings -> open gate.
    const first = get(testing.allocator, cwd);
    try testing.expect(!first.policy_scope_only);

    // Edit the settings AFTER the snapshot was taken. get() must keep returning
    // the frozen value (a mid-session edit does not change behavior).
    try tmp.dir.createDirPath(rt.io, ".claude");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".claude/settings.json",
        .data = "{\"disableAllHooks\":true}",
    });
    const still_cached = get(testing.allocator, cwd);
    try testing.expect(!still_cached.policy_scope_only);

    // Only an explicit refresh picks up the edit.
    const refreshed = refresh(testing.allocator, cwd);
    try testing.expect(refreshed.policy_scope_only);
    const after = get(testing.allocator, cwd);
    try testing.expect(after.policy_scope_only);
}

test "bench-r18: a project disableAllHooks:false overrides a true in user settings" {
    // Documented (hooks reference, "Disable or remove hooks"): "Claude Code
    // reads the value left after settings precedence applies, so a
    // `disableAllHooks: false` in a project's `.claude/settings.json`
    // overrides a `true` in your user settings."
    //
    // OR-ing the non-policy scopes together made the key a latch instead:
    // `.user` is the FIRST entry in the ascending `sourceOrder()`, so its
    // `true` ended the walk and no project file could turn hooks back on.
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, "home/.claude");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "home/.claude/settings.json",
        .data = "{\"disableAllHooks\":true}",
    });
    try tmp.dir.createDirPath(rt.io, "repo/.claude");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "repo/.claude/settings.json",
        .data = "{\"disableAllHooks\":false}",
    });

    const home = try test_helpers.tmpDirPath(allocator, &tmp, "home");
    defer allocator.free(home);
    const cwd = try test_helpers.tmpDirPath(allocator, &tmp, "repo");
    defer allocator.free(cwd);

    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();
    try env_mod.setOverride("HOME", home);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");

    const gate = computeGate(allocator, cwd);
    try testing.expect(!gate.disable_all);
    try testing.expect(!gate.policy_scope_only);
    try testing.expect(gate.plugin_hooks_allowed);
}

test "bench-r18: the resolved disableAllHooks is the highest scope that defines it" {
    // The other direction of the same rule, so the fix is a PRECEDENCE
    // resolution and not an inversion: a `true` in a scope above the `false`
    // still disables, and a scope that is silent about the key leaves the
    // decision to the scopes below it.
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, ".claude");
    // project says false, local (higher precedence) says true.
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".claude/settings.json",
        .data = "{\"disableAllHooks\":false}",
    });
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".claude/settings.local.json",
        .data = "{\"disableAllHooks\":true}",
    });

    const cwd = try test_helpers.tmpDirPath(allocator, &tmp, ".");
    defer allocator.free(cwd);

    const higher_true = computeGate(allocator, cwd);
    try testing.expect(higher_true.policy_scope_only);
    try testing.expect(!higher_true.plugin_hooks_allowed);

    // The highest non-policy scope -- `flag`, i.e. `--settings` -- is silent
    // about the key here, so the local `true` below it still stands.
    settings_sources.installFlagSource("{\"model\":\"claude-opus-5\"}");
    defer settings_sources.installFlagSource(null);
    try testing.expect(computeGate(allocator, cwd).policy_scope_only);

    // ...and when it does define the key, it has the last word.
    settings_sources.installFlagSource("{\"disableAllHooks\":false}");
    const flag_false = computeGate(allocator, cwd);
    try testing.expect(!flag_false.policy_scope_only);
    try testing.expect(flag_false.plugin_hooks_allowed);
}

test "bench-r18: safe mode is not undone by a settings disableAllHooks:false" {
    // Bare/safe mode is a launch-time switch, so a `false` sitting in a
    // settings file is not an answer to it -- and must not be, or a cloned
    // repository could undo `--safe-mode` for the session evaluating it.
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, ".claude");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".claude/settings.json",
        .data = "{\"disableAllHooks\":false}",
    });

    const cwd = try test_helpers.tmpDirPath(allocator, &tmp, ".");
    defer allocator.free(cwd);

    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();
    try env_mod.setOverride("ZCODE_SAFE_MODE", "1");

    const gate = computeGate(allocator, cwd);
    try testing.expect(!gate.disable_all);
    try testing.expect(gate.policy_scope_only);
}
