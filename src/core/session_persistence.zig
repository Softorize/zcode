//! `CLAUDE_CODE_SKIP_PROMPT_HISTORY`: the environment's way to keep a run off
//! disk.
//!
//! Single source of truth for "did the environment ask this run not to be
//! persisted", so the decision is computed in one place rather than
//! rediscovered at each of the four `removeSessionArtifacts` call sites.
//!
//! The documented contract is an equivalence, which is why this module exists
//! instead of a fourth bespoke env read:
//!
//!   - env-vars: "`CLAUDE_CODE_SKIP_PROMPT_HISTORY` -- Set to `1` to skip
//!     writing prompt history and session transcripts to disk. Sessions
//!     started with this variable set do not appear in `--resume`,
//!     `--continue`, or up-arrow history. Useful for ephemeral scripted
//!     sessions."
//!   - cli-reference, on `--no-session-persistence`: "Disable session
//!     persistence so sessions are not saved to disk and cannot be resumed.
//!     Print mode only. The `CLAUDE_CODE_SKIP_PROMPT_HISTORY` environment
//!     variable **does the same in any mode**."
//!
//! So this is not a second feature, it is a second way to reach the one
//! `--no-session-persistence` already reaches -- and the difference between
//! them is only the gate in front: the FLAG is refused outside `--print`
//! (`main.zig` exits 2), while the VARIABLE is documented to work in any
//! mode. That asymmetry is the whole reason `main.zig` applies this after
//! that validation rather than folding the variable into
//! `opts.no_session_persistence` at parse time: doing the latter would make
//! an exported variable turn every interactive `zcode` on the machine into an
//! exit-2 usage error, which is the opposite of "does the same in any mode".
//!
//! Env name policy follows `core/env.zig`'s dual-name convention: the
//! zcode-native `ZCODE_SKIP_PROMPT_HISTORY` is primary and the
//! `CLAUDE_CODE_SKIP_PROMPT_HISTORY` alias is accepted for parity. No new
//! toggle is invented here.

const std = @import("std");
const env = @import("env.zig");

/// Whether the environment asked this run to leave no transcript behind.
///
/// A *defined-falsy* value means no -- an explicit
/// `CLAUDE_CODE_SKIP_PROMPT_HISTORY=0` is how a wrapper script turns the
/// behaviour back off for a child it spawns, so a mere "is set" test would be
/// wrong. `isEnvTruthy` already has that rule, which is why the check goes
/// through it rather than `getenv`.
pub fn skipPromptHistory() bool {
    return env.isEnvTruthy("ZCODE_SKIP_PROMPT_HISTORY") or
        env.isEnvTruthy("CLAUDE_CODE_SKIP_PROMPT_HISTORY");
}

const testing = std.testing;

test "bench-r5 sessions: CLAUDE_CODE_SKIP_PROMPT_HISTORY and its zcode-native alias both read" {
    // Documented (env-vars): "Set to 1 to skip writing prompt history and
    // session transcripts to disk." Both spellings have to work, or the
    // dual-name convention is a half-promise.
    defer env.clearOverrides();

    env.clearOverrides();
    try testing.expect(!skipPromptHistory());

    try env.setOverride("CLAUDE_CODE_SKIP_PROMPT_HISTORY", "1");
    try testing.expect(skipPromptHistory());

    env.clearOverrides();
    try env.setOverride("ZCODE_SKIP_PROMPT_HISTORY", "1");
    try testing.expect(skipPromptHistory());
}

test "bench-r5 sessions: a defined-falsy value turns the skip back off" {
    // A wrapper that exports the variable needs a way to un-export it for one
    // child; "set, therefore skip" would take that away.
    defer env.clearOverrides();

    env.clearOverrides();
    try env.setOverride("CLAUDE_CODE_SKIP_PROMPT_HISTORY", "0");
    try testing.expect(!skipPromptHistory());

    try env.setOverride("CLAUDE_CODE_SKIP_PROMPT_HISTORY", "");
    try testing.expect(!skipPromptHistory());
}
