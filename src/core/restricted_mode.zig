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
