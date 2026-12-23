//! The `--add-dir` directories, as *discovery* roots rather than as a
//! file-access boundary.
//!
//! An additional directory is mostly a sandbox fact: `core/sandbox.zig` reads
//! `AgentRuntime.additional_directories` to decide which paths a tool may
//! touch. But the public permissions page ("Additional directories grant file
//! access, not configuration") carves out a short list of configuration types
//! that an added directory DOES contribute:
//!
//!   | Skills in `.claude/skills/`    | Yes, with live reload    |
//!   | Command files in `.claude/commands/` | Yes, without live reload |
//!   | Subagents in `.claude/agents/` | Yes, without live reload |
//!
//! and everything else -- CLAUDE.md, `.claude/rules/`, hooks, output styles,
//! the rest of `settings.json` -- stays out. So this module is deliberately
//! NOT "the additional-directories list": it is the narrower question "which
//! roots may a discovery scan add", and the two must not be conflated:
//!
//!   * **Only flag-added roots.** "These exceptions apply only to directories
//!     added with the `--add-dir` flag or the `/add-dir` command ...
//!     Directories listed in `permissions.additionalDirectories` in a
//!     settings file grant file access only and don't load any of the
//!     configuration below." A team's checked-in `additionalDirectories`
//!     array therefore reaches the sandbox list and never reaches this one.
//!   * **Through the `project` setting source.** "Skills, commands, and
//!     subagents from any flag-added directory load through the `project`
//!     setting source, so they don't load when you exclude that source with
//!     `--setting-sources`." `configRoots` applies that gate, so one call
//!     answers both the "is it flag-added" and the "is that source enabled"
//!     question and no consumer can forget half of it.
//!
//! Why a process-global rather than a parameter: `core/skills.zig` and
//! `core/agents.zig` are leaf modules whose `list(allocator, cwd)` signature
//! is called from ~40 places (slash commands, the CLI subcommands, the prompt
//! path, the Agent tool) and deliberately does not depend on `core/config.zig`.
//! `core/bare_mode.zig` and `core/restricted_mode.zig` already answer a
//! run-wide discovery question the same way. The list is installed exactly
//! once, from `main.zig`, before any turn runs or any sub-agent is spawned,
//! and is read-only afterwards -- which is what makes it safe for the
//! background-agent threads that read it concurrently.
//!
//! One documented half is still missing, and it is missing deliberately
//! rather than by oversight: "To load the skills, commands, and subagents
//! from a subdirectory of your primary working directory mid-session, run
//! `/add-dir` with that subdirectory's path." The slash command persists its
//! directories to `workspace_dirs.txt`, which outlives the session, so
//! installing from that list would make a `/add-dir` run two weeks ago a
//! configuration root for every session since. Only the flag installs here
//! until the persisted list distinguishes this session's additions.

const std = @import("std");
const settings_sources = @import("settings_sources.zig");

/// How many flag-added directories may become configuration roots, and how
/// much path text they may spend between them.
///
/// Fixed storage rather than an allocation, for one reason that matters: the
/// list lives for the whole process, so an allocated one is a block that is
/// never freed -- and zcode's leak checker is right to call that out, while a
/// `defer uninstall()` in `main` would not run on the `std.process.exit` paths
/// anyway. Static storage also keeps the module allocator-free, which is what
/// lets a leaf module read it from anywhere.
///
/// The caps are generous for the real case (a handful of directories) and both
/// fail the same way: an entry past the limit is dropped from DISCOVERY only.
/// It keeps its file access, because that list is `AgentRuntime.
/// additional_directories` and is not this one.
const max_roots = 16;
const max_text = 16 * 1024;

var text_buf: [max_text]u8 = undefined;
var text_used: usize = 0;
var root_slices: [max_roots][]const u8 = undefined;
var root_count: usize = 0;

/// Install the run's flag-added directories from the comma-joined carrier
/// `cli/args.zig` builds out of repeated `--add-dir <path>` flags (the same
/// value that reaches `Config.additional_directories`).
///
/// Replaces any previous installation. Blank entries are dropped; entries are
/// stored trimmed and otherwise verbatim, because a discovery scan resolves
/// them against the process cwd exactly as the sandbox does.
pub fn installFromCsv(csv: []const u8) void {
    uninstall();

    var it = std.mem.splitScalar(u8, csv, ',');
    while (it.next()) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len == 0) continue;
        if (root_count == max_roots) return;
        if (text_used + trimmed.len > text_buf.len) return;
        const dest = text_buf[text_used..][0..trimmed.len];
        @memcpy(dest, trimmed);
        text_used += trimmed.len;
        root_slices[root_count] = dest;
        root_count += 1;
    }
}

/// Drop the installed list. Called by `installFromCsv` before it fills a new
/// one, and by tests between cases.
pub fn uninstall() void {
    root_count = 0;
    text_used = 0;
}

/// Every flag-added root, with no setting-source gate. For callers that want
/// the raw list (diagnostics, tests); discovery scans use `configRoots`.
pub fn all() []const []const u8 {
    return root_slices[0..root_count];
}

/// The roots a `.claude/skills` / `.claude/agents` / `.claude/commands` scan
/// may add this run: the flag-added directories, or nothing when
/// `--setting-sources` (or `--restricted`, which resolves to the same
/// selection) switched the `project` source off.
pub fn configRoots() []const []const u8 {
    if (!settings_sources.sourceEnabled(.project)) return &.{};
    return all();
}

const testing = std.testing;

test "installFromCsv splits the carrier and drops blank entries" {
    defer uninstall();
    installFromCsv(" /one , ,/two,");
    const roots = all();
    try testing.expectEqual(@as(usize, 2), roots.len);
    try testing.expectEqualStrings("/one", roots[0]);
    try testing.expectEqualStrings("/two", roots[1]);
}

test "installFromCsv with nothing usable installs no roots" {
    defer uninstall();
    installFromCsv(" , ,");
    try testing.expectEqual(@as(usize, 0), all().len);
}

test "a second install replaces the first" {
    defer uninstall();
    installFromCsv("/one");
    installFromCsv("/two,/three");
    try testing.expectEqual(@as(usize, 2), all().len);
    try testing.expectEqualStrings("/two", all()[0]);
}

test "configRoots is empty while --setting-sources excludes the project source" {
    defer uninstall();
    defer settings_sources.installEnabledSources(null);

    installFromCsv("/extra");
    try testing.expectEqual(@as(usize, 1), configRoots().len);

    // `--setting-sources user`: "Skills, commands, and subagents from any
    // flag-added directory load through the `project` setting source, so they
    // don't load when you exclude that source."
    settings_sources.installEnabledSources(.{ .user = true, .project = false, .local = false });
    try testing.expectEqual(@as(usize, 0), configRoots().len);
    // The raw list is unchanged: the sandbox boundary is a different question.
    try testing.expectEqual(@as(usize, 1), all().len);
}
