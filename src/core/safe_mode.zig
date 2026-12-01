//! `--safe-mode`: the customization kill switch used to troubleshoot a broken
//! configuration.
//!
//! Single source of truth for "is this run in safe mode", so every subsystem
//! that would load a user-supplied customization asks exactly one question and
//! cannot drift from its neighbours -- the same shape, and for the same
//! reasons, as `core/bare_mode.zig`.
//!
//! The documented contract (public docs, the `--safe-mode` row of the CLI
//! reference) has three halves, and all three matter:
//!
//!   1. Customizations do not load: CLAUDE.md, skills, plugins, **hooks**, MCP
//!      servers, custom commands and agents, output styles, and the rest.
//!   2. "Authentication, model selection, built-in tools, and permissions work
//!      normally, which differs from `--bare`." So this is never a settings-file
//!      skip: a `permissions` block in `~/.claude/settings.json` still decides
//!      every call while the `hooks` block in that same file does not run.
//!   3. "Managed settings policy still applies, including policy-configured
//!      hooks." So safe mode is NOT an authority grant: it may never reach a
//!      decision reserved for the policy (enterprise managed) scope. In
//!      `core/hooks_snapshot.zig` it therefore degrades the run to
//!      `policy_scope_only`, exactly where bare mode and every other
//!      non-policy way of turning hooks off already lands -- never to
//!      `disable_all`, so a managed audit or guard hook survives a safe-mode
//!      run.
//!
//! Why an env var rather than `Config`: the gated subsystems are leaf modules
//! (`core/hooks.zig`, `core/hooks_snapshot.zig`) that deliberately do not
//! depend on `core/config.zig`. `src/cli/args.zig` mirrors `--safe-mode` into
//! `ZCODE_SAFE_MODE` at parse time for exactly this reason (and so a child
//! zcode spawns sees it too), the same pattern `--bare`/`ZCODE_SIMPLE` uses.
//! `Config.safe_mode` carries the same decision in-process for the callers
//! that already hold a `Config` (`core/prompt_engine.zig`, `main.zig`).
//!
//! The `CLAUDE_CODE_SAFE_MODE` alias follows `core/env.zig`'s dual-name
//! convention and is the name the public docs say the flag sets. No new
//! toggles are invented here.

const std = @import("std");
const env = @import("env.zig");

/// Whether this run is in safe mode.
///
/// Truthy `ZCODE_SAFE_MODE` (or the `CLAUDE_CODE_SAFE_MODE` alias) means yes.
/// A *defined-falsy* value means no -- an explicit `ZCODE_SAFE_MODE=0` is how a
/// wrapper script turns safe mode back off for a child it spawns, so it must
/// not read as "set, therefore safe mode".
pub fn enabled() bool {
    return env.isEnvTruthy("ZCODE_SAFE_MODE") or env.isEnvTruthy("CLAUDE_CODE_SAFE_MODE");
}

/// Whether user-supplied customization should be skipped for this run.
///
/// Spelled separately from `enabled()` at the call sites that are skipping a
/// *customization* (as opposed to, say, reporting the mode in `/status`), so
/// the intent reads at the gate. Today it is exactly safe mode.
pub fn skipsCustomization() bool {
    return enabled();
}

// ── Tests ──────────────────────────────────────────────────────────────

const testing = std.testing;

test "safe_mode: off by default, on for either env name" {
    defer env.clearOverrides();

    env.clearOverrides();
    try testing.expect(!enabled());
    try testing.expect(!skipsCustomization());

    try env.setOverride("ZCODE_SAFE_MODE", "1");
    try testing.expect(enabled());
    try testing.expect(skipsCustomization());

    env.clearOverrides();
    try env.setOverride("CLAUDE_CODE_SAFE_MODE", "true");
    try testing.expect(enabled());
}

test "safe_mode: a defined-falsy value is not safe mode" {
    defer env.clearOverrides();

    env.clearOverrides();
    try env.setOverride("ZCODE_SAFE_MODE", "0");
    try testing.expect(!enabled());

    try env.setOverride("ZCODE_SAFE_MODE", "false");
    try testing.expect(!enabled());

    try env.setOverride("ZCODE_SAFE_MODE", "");
    try testing.expect(!enabled());
}
