//! `--bare` / `--simple`: the auto-discovery kill switch (headless bare mode).
//!
//! Single source of truth for "is this run in bare mode", so every subsystem
//! that auto-discovers something from disk asks exactly one question and
//! cannot drift from its neighbours.
//!
//! The documented contract (public docs, "Start faster with bare mode" on the
//! headless page) has two halves, and BOTH matter:
//!
//!   1. Bare mode skips auto-discovery of hooks, skills, custom commands,
//!      subagents, installed plugins, MCP servers, auto memory, and CLAUDE.md.
//!   2. Bare mode STILL reads the settings files and their permission rules.
//!
//! Half 2 is why this gate is deliberately *per-subsystem* and never
//! "ignore `settings.json`". A deny rule in `~/.claude/settings.json` must
//! still deny under `--bare`, and an allow rule in the very same file must
//! still allow -- while the `hooks` block in that file does not run. So the
//! gate is consulted at each discovery entry point (hook dispatch, the
//! skills/commands/agents/plugins `list()` scans, the MCP scoped-config
//! switch, instruction-file discovery, the auto-memory chain) and never at
//! the settings reader.
//!
//! Why an env var rather than `Config`: the gated subsystems are leaf modules
//! (`core/hooks*.zig`, `core/skills.zig`, `core/commands.zig`,
//! `core/agents.zig`, `core/plugins.zig`) that deliberately do not depend on
//! `core/config.zig`. `src/cli/args.zig` mirrors `--bare` into `ZCODE_SIMPLE`
//! at parse time for exactly this reason (and so a spawned child sees it too),
//! the same pattern `core/memory_gate.zig` already keys off. `Config.bare`
//! carries the same decision in-process for the callers that already hold a
//! `Config` (`core/prompt_engine.zig`, `main.zig`); the two are set from the
//! one flag and are documented to agree.
//!
//! The `CLAUDE_CODE_SIMPLE` alias follows `core/env.zig`'s dual-name
//! convention. No new toggles are invented here.

const std = @import("std");
const env = @import("env.zig");

/// Whether this run is in bare mode.
///
/// Truthy `ZCODE_SIMPLE` (or the `CLAUDE_CODE_SIMPLE` alias) means yes. A
/// *defined-falsy* value means no -- an explicit `ZCODE_SIMPLE=0` is how a
/// wrapper script turns bare mode back off for a child it spawns, so it must
/// not read as "set, therefore bare".
pub fn enabled() bool {
    return env.isEnvTruthy("ZCODE_SIMPLE") or env.isEnvTruthy("CLAUDE_CODE_SIMPLE");
}

/// Whether on-disk auto-discovery should be skipped for this run.
///
/// Spelled separately from `enabled()` at the call sites that are skipping a
/// *discovery scan* (as opposed to, say, reporting the mode in `/status`), so
/// the intent reads at the gate and a future "bare but discover X" carve-out
/// has one place to land. Today it is exactly bare mode.
pub fn skipsDiscovery() bool {
    return enabled();
}

// ── Tests ──────────────────────────────────────────────────────────────

const testing = std.testing;

test "bare_mode: off by default, on for either env name" {
    defer env.clearOverrides();

    env.clearOverrides();
    try testing.expect(!enabled());
    try testing.expect(!skipsDiscovery());

    try env.setOverride("ZCODE_SIMPLE", "1");
    try testing.expect(enabled());
    try testing.expect(skipsDiscovery());

    // The claude-code alias works the same way.
    env.clearOverrides();
    try env.setOverride("CLAUDE_CODE_SIMPLE", "true");
    try testing.expect(enabled());
}

test "bare_mode: a defined-falsy value is not bare mode" {
    defer env.clearOverrides();

    env.clearOverrides();
    try env.setOverride("ZCODE_SIMPLE", "0");
    try testing.expect(!enabled());

    try env.setOverride("ZCODE_SIMPLE", "false");
    try testing.expect(!enabled());

    // And an empty value is not "set, therefore bare" either.
    try env.setOverride("ZCODE_SIMPLE", "");
    try testing.expect(!enabled());
}
