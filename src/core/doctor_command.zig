//! `DISABLE_DOCTOR_COMMAND`: the one switch that hides the `/doctor` setup
//! checkup from a session.
//!
//! Public docs, env-vars: "Set to `1` to hide the `/doctor` setup checkup
//! skill and its `/checkup` alias. Useful for managed deployments where users
//! shouldn't run setup diagnostics from a session. The `claude doctor`
//! terminal command still runs."
//!
//! Two things follow from that wording, and this module exists so both read
//! the same predicate:
//!
//!   * "hide" means the session surface, not the binary. `zcode doctor` /
//!     `zcode doctor enterprise` (`core/enterprise_doctor.zig`, dispatched
//!     from `main.zig`) are terminal commands and keep working -- the docs
//!     say so explicitly, and a read-only installation report a user asked
//!     for on the command line is not "running setup diagnostics from a
//!     session".
//!   * hidden means *gone*, not merely unlisted. A managed deployment that
//!     sets this must not be able to reach the checkup by typing its name
//!     anyway, so the REPL dispatcher treats `/doctor` and `/checkup` as
//!     unrecognised (the same shape `core/removed_commands.zig` uses), the
//!     "/" typeahead stops offering them, and the `system:init` inventory
//!     stops publishing them.
//!
//! It is deliberately NOT the `disableBundledSkills` switch: skills.md says
//! `/doctor` "stays typable when `disableBundledSkills` is on. To hide it, set
//! the `DISABLE_DOCTOR_COMMAND` environment variable". The two take away
//! disjoint things, so they are two predicates in two modules
//! (`core/skill_settings.bundledSkillsDisabled` is the other).
//!
//! Pure except for the one env read; a command name in, a bool out.

const std = @import("std");
const env = @import("env.zig");

pub const DISABLE_DOCTOR_ENV = "DISABLE_DOCTOR_COMMAND";

/// The bare names (no leading `/`) this variable hides: the skill and the one
/// documented alias, and nothing else. `/skill-doctor` is a different command
/// (a per-skill context-cost report) and is NOT on this list -- the docs name
/// the setup checkup and its `/checkup` alias, and a prefix match would have
/// taken `skill-doctor` with it.
pub const hidden_names = [_][]const u8{ "doctor", "checkup" };

/// True when `DISABLE_DOCTOR_COMMAND` is set truthy for this session.
pub fn hidden() bool {
    return env.isEnvTruthy(DISABLE_DOCTOR_ENV);
}

/// True when `bare_name` (no leading `/`, case-insensitive) is one of the
/// names this variable hides. Says nothing about whether it is set; callers
/// that need both ask `isHiddenNow`.
pub fn namesTheCheckup(bare_name: []const u8) bool {
    for (hidden_names) |n| {
        if (std.ascii.eqlIgnoreCase(n, bare_name)) return true;
    }
    return false;
}

/// True when `command` -- a REPL line such as `/doctor`, `/checkup`, or
/// `/doctor prompt-audit` -- must behave as if it did not exist.
///
/// Matches the leading word only, so an argument cannot smuggle the checkup
/// past the gate, and requires the `/` so a user prompt that merely starts
/// with the word "doctor" is untouched.
pub fn isHiddenCommand(command: []const u8) bool {
    if (!hidden()) return false;
    if (command.len < 2 or command[0] != '/') return false;
    const rest = command[1..];
    const head = blk: {
        const cut = std.mem.indexOfAny(u8, rest, " \t") orelse break :blk rest;
        break :blk rest[0..cut];
    };
    return namesTheCheckup(head);
}

const testing = std.testing;

test "namesTheCheckup: the skill and its documented alias, case-insensitively" {
    try testing.expect(namesTheCheckup("doctor"));
    try testing.expect(namesTheCheckup("Doctor"));
    try testing.expect(namesTheCheckup("checkup"));
    // A different command that merely contains the word.
    try testing.expect(!namesTheCheckup("skill-doctor"));
    try testing.expect(!namesTheCheckup("doctors"));
    try testing.expect(!namesTheCheckup(""));
}

test "isHiddenCommand: unset leaves every spelling dispatchable" {
    defer env.clearOverrides();
    env.clearOverrides();

    try testing.expect(!hidden());
    try testing.expect(!isHiddenCommand("/doctor"));
    try testing.expect(!isHiddenCommand("/checkup"));
}

test "isHiddenCommand: set hides the leading word with or without arguments" {
    defer env.clearOverrides();
    env.clearOverrides();
    try env.setOverride(DISABLE_DOCTOR_ENV, "1");

    try testing.expect(hidden());
    try testing.expect(isHiddenCommand("/doctor"));
    try testing.expect(isHiddenCommand("/checkup"));
    try testing.expect(isHiddenCommand("/doctor prompt-audit"));
    // Not the report command, not a bare word, not a prompt.
    try testing.expect(!isHiddenCommand("/skill-doctor"));
    try testing.expect(!isHiddenCommand("doctor"));
    try testing.expect(!isHiddenCommand("/"));
}
