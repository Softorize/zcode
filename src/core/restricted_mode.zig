//! `--restricted`: the evaluation-harness lockdown, reached from the
//! environment instead of the command line.
//!
//! Single source of truth for "did an operator ask for restricted mode via the
//! environment", the same shape -- and for the same reason -- as
//! `core/safe_mode.zig` and `core/bare_mode.zig`: the flag and the variable are
//! two ways of reaching ONE decision, and nothing may consult only the flag.
//!
//! The documented contract (public docs, the `CLAUDE_CODE_RESTRICTED` row of
//! the environment-variables reference) is "set to 1 to start the session in
//! restricted mode, the same as passing `--restricted`", plus one carve-out:
//! "Claude Code ignores this variable in a settings file's `env` block."
//!
//! Both halves matter, and the carve-out is the load-bearing one. Restricted
//! mode exists so a harness can evaluate code it does not trust, so the
//! variable is read from the process environment the LAUNCHER controls and
//! never from a file the evaluated checkout controls. A repository that could
//! set it would be able to switch the mode ON for someone (a confusing footgun
//! -- the command-running tools vanish with nothing on the command line to
//! explain it) and, worse, a future "0 turns it back off" reading would be a
//! lockdown bypass. Two independent things keep that shut:
//!
//!   1. `main.zig` OR's `enabled()` into `opts.restricted` immediately after
//!      argument parsing -- before `applySettingsEnvToProcess` installs any
//!      name from a settings `env` block -- so the answer is already fixed by
//!      the time a file could speak.
//!   2. `main.zig`'s `appliesLateSafely` lists both spellings in its
//!      `too_late` set, so the in-process override is never installed at all.
//!      The variable keeps its documented *subprocess* effect through
//!      `cfg.settings_env`, which is the direction a spawned tool legitimately
//!      inherits, exactly as `ZCODE_SIMPLE` / `ZCODE_SAFE_MODE` already do.
//!
//! Why `main.zig` OR's this into `opts.restricted` rather than every consumer
//! calling `enabled()`: restricted mode is decided in three places that run at
//! very different times -- the settings-source selection
//! (`settings_sources.selectionFor`, before the config is even loaded), the
//! `bypassPermissions` refusal, and the advertised tool-set filter in
//! `agent_tools.zig` via `Config.restricted`. All three already read
//! `opts.restricted`, so folding the variable into that one field is what makes
//! them agree. Consulting only the flag left the variable doing nothing at all:
//! a locked-down container image that exported it still advertised `Bash`,
//! still loaded the evaluated repository's own `.claude/settings.json`, and
//! still accepted `--dangerously-skip-permissions`.
//!
//! Unlike `--bare` and `--safe-mode`, the flag is NOT mirrored back into the
//! environment: every restricted-mode gate reads `opts.restricted` /
//! `Config.restricted`, so there is no leaf module that would need the env var
//! to see the flag. Mirroring would instead export the mode to every tool
//! subprocess, which is a different (and undocumented) behaviour.
//!
//! The `ZCODE_RESTRICTED` spelling follows `core/env.zig`'s dual-name
//! convention. No new toggles are invented here.

const std = @import("std");
const env = @import("env.zig");

/// Whether the environment asks for restricted mode.
///
/// Truthy `ZCODE_RESTRICTED` (or the `CLAUDE_CODE_RESTRICTED` alias the public
/// docs name) means yes. A *defined-falsy* value means no -- an explicit
/// `CLAUDE_CODE_RESTRICTED=0` is how a wrapper script turns the mode back off
/// for a child it spawns, so it must not read as "set, therefore restricted".
///
/// Note that `false` here never UN-restricts a run: `main.zig` OR's this into
/// `opts.restricted`, so a `--restricted` on the command line still wins. The
/// variable can only ever add the mode, never remove it.
pub fn enabled() bool {
    return env.isEnvTruthy("ZCODE_RESTRICTED") or env.isEnvTruthy("CLAUDE_CODE_RESTRICTED");
}

// ── The in-process latch ──────────────────────────────────────────────────
//
// `enabled()` answers only for the environment. The FLAG is deliberately not
// mirrored into the environment (see the header), and `opts.restricted` /
// `Config.restricted` only reach the consumers that hold one of those two
// structs. Three families of gate hold neither:
//
//   - the leaf discovery modules (`core/hooks.zig`, `core/skills.zig`,
//     `core/commands.zig`, `core/agents.zig`, `core/plugins.zig`), which
//     deliberately do not depend on `core/config.zig` -- the same reason
//     `core/bare_mode.zig` and `core/safe_mode.zig` exist as env modules;
//   - `core/permission_rules.zig`'s bypass predicate, which is called
//     MID-SESSION from `/yolo`, `/permissions mode` and the SDK's
//     `set_permission_mode` control request, where the only thing in scope is
//     an allocator and a cwd;
//   - `core/config_parse.zig`'s workspace-authority decision, which runs while
//     the `Config` it is building does not exist yet.
//
// So the flag is latched here, once, from `main.zig`, next to the other
// `install*` calls and before the first settings read.

var flag_latched: bool = false;

/// Latch `--restricted` for the rest of the process.
///
/// MONOTONIC on purpose: `on == false` is a no-op, so nothing that runs later
/// -- a second parse, a settings key, a mid-session command, an env var a
/// subsystem installs through `core/env.zig`'s override map -- can take the
/// mode back off. Restricted mode is a promise to whoever launched the
/// process; a way to un-promise it would make every gate below it advisory.
///
/// Idempotent, and safe to call with the already-OR'd `opts.restricted` (which
/// is what `main.zig` passes, so the flag and `CLAUDE_CODE_RESTRICTED` land in
/// one latch).
pub fn install(on: bool) void {
    if (on) flag_latched = true;
}

/// Whether THIS RUN is in restricted mode, from either source.
///
/// The one question every gate asks. `enabled()` is the environment half and
/// is kept separate only because `main.zig` needs it before the latch exists
/// (it OR's the variable into `opts.restricted`, which is what then gets
/// latched) and because `appliesLateSafely` needs to reason about the variable
/// by name.
pub fn active() bool {
    return flag_latched or enabled();
}

/// Whether on-disk auto-discovery of WORKSPACE- and USER-supplied extensions
/// is skipped for this run.
///
/// Spelled separately from `active()` at the discovery gates, exactly as
/// `bare_mode.skipsDiscovery()` is spelled separately from `bare_mode.enabled()`,
/// so the intent reads at the gate rather than being inferred from the mode
/// name. Today it is exactly restricted mode.
///
/// What this covers and why it is wider than the documented sentence: the
/// documented contract is that a restricted session "loads only managed
/// settings and `--settings`". Hooks, plugins, custom commands, subagents and
/// skills are not settings *keys*, but every one of them is a file the
/// evaluated checkout (or the home directory of whoever it is being evaluated
/// for) can write, and every one of them can reach a process -- a `hooks`
/// entry and a plugin manifest run a command outright, a custom command can
/// carry a `!`-prefixed shell preamble, and an agent or skill frontmatter can
/// declare its own hooks. Restricted mode exists so an evaluation harness can
/// trust the sandbox it launched, so the fail-closed reading wins: nothing that
/// can execute code and came from inside the sandbox is loaded.
///
/// What it deliberately does NOT cover, because those arrive from OUTSIDE the
/// sandbox and are the launcher's own voice -- the same reason `--settings`
/// survives:
///
///   - managed/policy settings and their hooks,
///   - `--settings`, `--mcp-config`, `--agents`,
///     `--plugin-dir`/`--plugin-url`,
///   - the built-in agents and bundled skills, which are compiled into the
///     binary and are not discovered from disk at all,
///   - zcode's own `~/.zcode/config.toml`, which is how the machine is pointed
///     at a provider and a credential: a restricted run that could not
///     authenticate would not be a locked-down run, it would be a broken one.
///     The repo-supplied TOML layers are a different matter and are forced to
///     `.restricted` authority (see `core/config_parse.zig`).
pub fn skipsWorkspaceExtensions() bool {
    return active();
}

/// Test-only: drop the latch so the next case starts un-restricted. Not for
/// production use -- `install` is monotonic precisely so no production path
/// has this.
pub fn resetForTest() void {
    flag_latched = false;
}

// ── Tests ──────────────────────────────────────────────────────────────

const testing = std.testing;

test "restricted_mode: off by default, on for either env name" {
    defer env.clearOverrides();

    env.clearOverrides();
    try testing.expect(!enabled());

    try env.setOverride("ZCODE_RESTRICTED", "1");
    try testing.expect(enabled());

    // The claude-code alias -- the spelling the public docs name -- works the
    // same way.
    env.clearOverrides();
    try env.setOverride("CLAUDE_CODE_RESTRICTED", "1");
    try testing.expect(enabled());

    env.clearOverrides();
    try env.setOverride("CLAUDE_CODE_RESTRICTED", "true");
    try testing.expect(enabled());
}

test "restricted_mode: a defined-falsy value is not restricted mode" {
    defer env.clearOverrides();

    env.clearOverrides();
    try env.setOverride("CLAUDE_CODE_RESTRICTED", "0");
    try testing.expect(!enabled());

    try env.setOverride("CLAUDE_CODE_RESTRICTED", "false");
    try testing.expect(!enabled());

    // And an empty value is not "set, therefore restricted" either.
    try env.setOverride("CLAUDE_CODE_RESTRICTED", "");
    try testing.expect(!enabled());
}

test "bench-r7 restricted: the latch answers for the flag, which the environment never sees" {
    defer env.clearOverrides();
    defer resetForTest();

    env.clearOverrides();
    resetForTest();
    try testing.expect(!active());
    try testing.expect(!skipsWorkspaceExtensions());

    // `--restricted` is NOT mirrored into the environment (see the header), so
    // `enabled()` stays false while the run is restricted. Every gate reads
    // `active()` for exactly this reason.
    install(true);
    try testing.expect(active());
    try testing.expect(skipsWorkspaceExtensions());
    try testing.expect(!enabled());
}

test "bench-r7 restricted: the latch is monotonic -- nothing later can un-restrict the run" {
    defer env.clearOverrides();
    defer resetForTest();

    // Requirement: restricted mode "cannot be undone by a later flag, env var
    // or settings key". Two independent things make that true, and this pins
    // the first: `install(false)` is a no-op, so a second argument parse, a
    // re-entered `load()`, or any later caller that happens to pass the
    // un-set flag cannot clear the latch.
    env.clearOverrides();
    resetForTest();
    install(true);
    install(false);
    try testing.expect(active());

    // And the second: a defined-falsy environment value turns the ENV half
    // off (that is how a wrapper un-restricts a child it spawns) without
    // touching the latch this process already holds.
    try env.setOverride("CLAUDE_CODE_RESTRICTED", "0");
    try testing.expect(!enabled());
    try testing.expect(active());
}

test "bench-r7 restricted: the environment alone is enough, with no flag latched" {
    defer env.clearOverrides();
    defer resetForTest();

    // `CLAUDE_CODE_RESTRICTED=1` is documented as "the same as passing
    // `--restricted`", so every gate that reads `active()` has to see it even
    // though `main.zig` never latched anything.
    env.clearOverrides();
    resetForTest();
    try env.setOverride("CLAUDE_CODE_RESTRICTED", "1");
    try testing.expect(active());
    try testing.expect(skipsWorkspaceExtensions());
}
