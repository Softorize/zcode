//! Memory taxonomy + save-instruction prompt block (memory-02).
//!
//! Builds the prompt block that lets the main agent self-manage its
//! persistent file-based memory. The text teaches the closed four-type
//! taxonomy (`user`, `feedback`, `project`, `reference`), when/how to save,
//! what NOT to save, the two-step `MEMORY.md` save protocol, and a grep-based
//! section on finding older context.
//!
//! Provenance: this module was originally a port of the reference's
//! `buildMemoryLines` / taxonomy text:
//!   - claude-code-main/src/memdir/memdir.ts:199-266 (`buildMemoryLines`)
//!   - claude-code-main/src/memdir/memdir.ts:375-407 (`buildSearchingPastContextSection`)
//!   - claude-code-main/src/memdir/memoryTypes.ts:113-271 (the section constants)
//! On 2026-12-24 every prose passage was replaced with original zcode text
//! written from a functional description of what each passage must do; see
//! PROVENANCE.md. The structure (types as `###` subsections, section order
//! and headings) is new. Kept from the port: the four type names, the
//! frontmatter field names, the index protocol and its line/byte limits, and
//! the truncation algorithm.
//!
//! DIVERGENCE FROM zcode's memory.zig categories. zcode's `memory.zig`
//! recognizes two extra categories the reference lacks -- `rule` / `always`
//! -- which drive the `# ABSOLUTE RULES` always-include render. Those stay as a
//! zcode-only extension in memory.zig. This taxonomy *prompt* intentionally
//! teaches ONLY the four reference types so the model writes parity-shaped
//! files (frontmatter `type:` is one of the four). Do not add `rule`/`always`
//! to the taxonomy text here.
//!
//! NO-LONG-DASH NOTE. Per the project's hard no-long-dash rule the text
//! below uses no em dashes (U+2014), en dashes (U+2013), or right-arrows
//! (U+2192). A unit test asserts the output contains none of them.

const std = @import("std");
const std_io = @import("std_io.zig");

// ---------------------------------------------------------------------------
// Entrypoint constants (shared with Task 3 / dream.zig).
// ---------------------------------------------------------------------------

pub const ENTRYPOINT_NAME = "MEMORY.md";
pub const MAX_ENTRYPOINT_LINES = 200;
pub const MAX_ENTRYPOINT_BYTES = 25_000;

// ---------------------------------------------------------------------------
// MEMORY.md index truncation (memory-04 + memory-11).
// Ported from memdir.ts:57-103 (`truncateEntrypointContent`). The index is
// always loaded into the system prompt, so it is capped on BOTH a line limit
// (200) and a byte limit (25000). Line-truncation happens first (a natural
// boundary), then byte-truncation cuts at the last newline before the cap so
// no line is severed mid-content. A warning naming exactly which cap fired is
// appended. The byte check uses the ORIGINAL trimmed byte count (not the post-
// line-truncation size) so long-line indexes -- the failure mode the byte cap
// targets -- still trigger the byte warning.
//
// The algorithm and the two limits are kept from the port. The warning's
// wording was originally ported too; it was replaced on 2026-12-24 with
// original zcode text written from a functional description (it still names
// which cap fired, with the numbers). See PROVENANCE.md.
// ---------------------------------------------------------------------------

pub const Truncation = struct {
    /// The (possibly truncated) content, with the warning appended when a cap
    /// fired. Caller owns this slice.
    content: []u8,
    /// Line count of the original trimmed input (split on '\n', JS-`split`
    /// semantics: N newlines -> N+1 segments for a non-empty string).
    line_count: usize,
    /// Byte count of the original trimmed input.
    byte_count: usize,
    was_line_truncated: bool,
    was_byte_truncated: bool,
};

/// Format a byte size the way the reference's `formatFileSize` does
/// (utils/format.ts:9): "<n> bytes" below 1KB, "<x.y>KB"/"<x.y>MB"/"<x.y>GB"
/// above, trimming a trailing ".0". Caller owns the returned slice.
fn formatFileSize(allocator: std.mem.Allocator, size_in_bytes: usize) ![]u8 {
    const bytes_f: f64 = @floatFromInt(size_in_bytes);
    const kb = bytes_f / 1024.0;
    if (kb < 1.0) {
        return std.fmt.allocPrint(allocator, "{d} bytes", .{size_in_bytes});
    }
    if (kb < 1024.0) {
        return formatOneDecimal(allocator, kb, "KB");
    }
    const mb = kb / 1024.0;
    if (mb < 1024.0) {
        return formatOneDecimal(allocator, mb, "MB");
    }
    const gb = mb / 1024.0;
    return formatOneDecimal(allocator, gb, "GB");
}

/// Print `value` to one decimal place, drop a trailing ".0", then append the
/// unit suffix. Mirrors the reference `toFixed(1).replace(/\.0$/, '')` shape.
fn formatOneDecimal(allocator: std.mem.Allocator, value: f64, unit: []const u8) ![]u8 {
    var buf: [64]u8 = undefined;
    const one_dp = try std.fmt.bufPrint(&buf, "{d:.1}", .{value});
    const trimmed = if (std.mem.endsWith(u8, one_dp, ".0"))
        one_dp[0 .. one_dp.len - 2]
    else
        one_dp;
    return std.fmt.allocPrint(allocator, "{s}{s}", .{ trimmed, unit });
}

/// Count lines the way JS `string.split('\n').length` does: a non-empty string
/// with K newlines yields K+1 segments; the empty string yields 1.
fn countLines(s: []const u8) usize {
    var count: usize = 1;
    for (s) |c| {
        if (c == '\n') count += 1;
    }
    return count;
}

/// Slice off everything after the first `max_lines` lines (the first
/// `max_lines - 1` newlines plus the run of text up to the next newline).
/// Returns a sub-slice of `s` (no allocation). When `s` has at most
/// `max_lines` lines, returns `s` unchanged.
fn takeFirstLines(s: []const u8, max_lines: usize) []const u8 {
    if (max_lines == 0) return s[0..0];
    var seen: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\n') {
            seen += 1;
            if (seen == max_lines) return s[0..i];
        }
    }
    return s;
}

/// Truncate `MEMORY.md` content to the line AND byte caps, appending a warning
/// naming which cap fired. See the module-level note above for the algorithm.
/// `raw` is the on-disk content (caller does not need to pre-trim).
/// Caller owns `Truncation.content`.
pub fn truncateEntrypoint(allocator: std.mem.Allocator, raw: []const u8) !Truncation {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    const line_count = countLines(trimmed);
    const byte_count = trimmed.len;

    const was_line_truncated = line_count > MAX_ENTRYPOINT_LINES;
    // Check the ORIGINAL byte count: long lines are the failure mode the byte
    // cap targets, so the post-line-truncation size would understate it.
    const was_byte_truncated = byte_count > MAX_ENTRYPOINT_BYTES;

    if (!was_line_truncated and !was_byte_truncated) {
        return .{
            .content = try allocator.dupe(u8, trimmed),
            .line_count = line_count,
            .byte_count = byte_count,
            .was_line_truncated = false,
            .was_byte_truncated = false,
        };
    }

    // Line-truncate first (natural boundary), then byte-truncate at the last
    // newline at or before the cap so we never cut mid-line.
    var truncated: []const u8 = if (was_line_truncated)
        takeFirstLines(trimmed, MAX_ENTRYPOINT_LINES)
    else
        trimmed;

    if (truncated.len > MAX_ENTRYPOINT_BYTES) {
        // lastIndexOf('\n', MAX_ENTRYPOINT_BYTES): the last newline at or before
        // the cap index. Search within the [0, cap] prefix.
        const search_end = @min(truncated.len, MAX_ENTRYPOINT_BYTES + 1);
        const cut_at: ?usize = std.mem.lastIndexOfScalar(u8, truncated[0..search_end], '\n');
        if (cut_at) |idx| {
            // idx > 0 in practice; fall back to the hard cap if the only
            // newline is at byte 0 (degenerate leading-newline input).
            truncated = truncated[0..(if (idx > 0) idx else MAX_ENTRYPOINT_BYTES)];
        } else {
            truncated = truncated[0..MAX_ENTRYPOINT_BYTES];
        }
    }

    // Build the cap-naming reason.
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    try out.writer().writeAll(truncated);
    try out.writer().writeAll("\n\n> WARNING: " ++ ENTRYPOINT_NAME ++ " was cut short: ");

    if (was_byte_truncated and !was_line_truncated) {
        const bc = try formatFileSize(allocator, byte_count);
        defer allocator.free(bc);
        const lim = try formatFileSize(allocator, MAX_ENTRYPOINT_BYTES);
        defer allocator.free(lim);
        try out.writer().print("it is {s}, over the {s} limit, so its entries are too long", .{ bc, lim });
    } else if (was_line_truncated and !was_byte_truncated) {
        try out.writer().print("it has {d} lines, over the {d}-line limit", .{ line_count, MAX_ENTRYPOINT_LINES });
    } else {
        const bc = try formatFileSize(allocator, byte_count);
        defer allocator.free(bc);
        try out.writer().print("it has {d} lines and {s}, over both limits", .{ line_count, bc });
    }

    try out.writer().writeAll(". Only the beginning was loaded. Keep each index entry to one line of under ~200 characters and move details into topic files.");

    return .{
        .content = try out.toOwnedSlice(),
        .line_count = line_count,
        .byte_count = byte_count,
        .was_line_truncated = was_line_truncated,
        .was_byte_truncated = was_byte_truncated,
    };
}

// ---------------------------------------------------------------------------
// The prose constants below (DIR_EXISTS_GUIDANCE through
// MEMORY_FRONTMATTER_EXAMPLE).
//
// Provenance: originally ported from Claude Code's memory prompt:
// memoryTypes.ts:113-178 (TYPES_SECTION_INDIVIDUAL), :183-195 (what not to
// save), :216-222 (WHEN_TO_ACCESS_SECTION + drift caveat), :240-256 (trusting
// recall), :261-271 (MEMORY_FRONTMATTER_EXAMPLE), and memdir.ts:254-257
// (persistence). Replaced on 2026-12-24 with original zcode text written from
// a functional description of each passage; see PROVENANCE.md. What is kept
// from the reference is functional: the closed four-type taxonomy (`user`,
// `feedback`, `project`, `reference`), the frontmatter field names, the
// MEMORY.md index protocol and its limits.
// ---------------------------------------------------------------------------

const DIR_EXISTS_GUIDANCE =
    "The directory is already there: write files into it with the Write tool, without running mkdir or checking that it exists.";

// `## Memory types`. Exposed pub so the turn-end extraction agent
// (core/extract_memories.zig) can reuse the exact same taxonomy text the
// system prompt teaches, keeping the main-agent write path and the forked
// extraction write path in sync.
pub const TYPES_SECTION_INDIVIDUAL =
    \\## Memory types
    \\
    \\Every memory has exactly one of these four types. Put the name, as written here, in the file's `type:` field.
    \\
    \\### `user`
    \\Who the user is: their role, goals, responsibilities, and what they already know. Use it to pitch explanations and choices at their level; you would work differently with a staff engineer than with someone writing their first program. Save it whenever you learn such a detail. Leave out judgements about the person and anything unrelated to the work you do together.
    \\Examples:
    \\- "I run the billing service but I've never touched the iOS app" -> save: owns the billing backend, new to the iOS client; explain mobile code by comparison with backend ideas.
    \\- "I'm a statistician checking how our sampling works" -> save: statistician, currently reviewing the sampling code; precise maths is welcome, framework jargon needs explaining.
    \\
    \\### `feedback`
    \\How the user wants the work done. Save corrections ("no, not like that", "stop doing X") and also the quieter signals that a non-obvious choice was right ("yes, exactly", or an unusual approach accepted without objection). If you keep only corrections you will avoid old mistakes but drift away from what already worked, and grow over-cautious. Write the rule first, then a **Why:** line with the reason the user gave and a **How to apply:** line saying where it applies, so you can judge edge cases later. These memories exist so the user never has to give the same guidance twice.
    \\Examples:
    \\- "don't add retries to the payment client, a duplicate charge last spring came from exactly that" -> save: no automatic retries in the payment client. Why: a retry once caused a duplicate charge. How to apply: any change to payment request code.
    \\- "keep your answers short, I read the diff anyway" -> save: this user wants brief replies without an end-of-turn summary.
    \\- "one commit for the whole rename was right, splitting it would have been noise" -> save: for mechanical renames the user prefers a single commit. This confirmed a choice I made; it is a validated preference, not a correction.
    \\
    \\### `project`
    \\Facts about the work that neither the code nor git history shows: goals, deadlines, incidents, who is doing what and why. They change quickly, so keep them current. Turn relative dates into absolute ones when you save ("next Friday" becomes "2026-04-17") so the memory still reads correctly later. Write the fact or decision first, then **Why:** and **How to apply:** lines; the reason is what tells a later reader whether the memory still matters. Use these to understand what lies behind a request and to make better suggestions.
    \\Examples:
    \\- "the API freeze starts after Tuesday, the partner integration ships then" -> save: API freeze from 2026-04-14 for the partner launch; flag schema changes planned after that date.
    \\- "we're dropping the XML export because the last customer using it left" -> save: XML export removal is driven by zero remaining users, not by code quality; do not spend effort keeping it compatible.
    \\
    \\### `reference`
    \\Where to find information that lives outside the project: which tracker holds a team's bugs, which channel collects feedback, which dashboard on-call watches. Save it when you learn such a place and what it is for. Use it when the user mentions an external system, or asks for something that probably lives in one.
    \\Examples:
    \\- "release blockers are tracked on the Jira board RELEASE" -> save: release blockers live on Jira board RELEASE.
    \\- "metrics.internal/d/queue-depth is the graph that pages on-call" -> save: on-call queue-depth dashboard at metrics.internal/d/queue-depth; check it when changing the job queue.
    \\
;

// `## Never save these`.
pub const WHAT_NOT_TO_SAVE_SECTION =
    \\## Never save these
    \\
    \\- How the code is built: patterns, conventions, architecture, file paths, project layout. Reading the project answers these.
    \\- Change history: recent commits, who changed what. `git log` and `git blame` are the source of truth.
    \\- Fix recipes and debugging steps. The fix lives in the code and its reasoning in the commit message.
    \\- Anything a CLAUDE.md file already says.
    \\- Short-lived task details: work in progress, temporary state, what this conversation is currently about.
    \\
    \\This list holds even when the user explicitly asks you to save one of these. Then ask what was surprising or non-obvious about it, and save only that part.
    \\
;

// `## Using what you remember`: when to read memory, the ignore rule, the
// staleness caveat, and checking a memory before recommending from it.
const USING_MEMORY_SECTION =
    \\## Using what you remember
    \\
    \\Read your memories when they look relevant or when the user refers to earlier work. You must read them when the user asks you to check, recall, or remember something. If the user tells you to ignore memory or not to use it, behave as if MEMORY.md were empty: do not apply, cite, compare against, or mention anything stored there.
    \\
    \\A memory describes the moment it was written. Before you answer from it or build on it, check it against the current files or resources. When it disagrees with what you see now, trust what you see, and fix or delete the stale memory instead of acting on it.
    \\
    \\This matters most before you recommend something. A memory that names a file, function, or flag shows only that it existed when the memory was written; it may since have been renamed, removed, or never merged. Check that a named file exists, grep for a named function or flag, and verify before the user acts on your advice rather than only asking about history. Saying "my memory mentions X" is not the same as knowing X exists today.
    \\
    \\A memory that sums up repository state, such as an activity log or an architecture snapshot, is frozen at its date. For questions about recent or current state, read the code or `git log` instead.
    \\
;

// `## Memory, plans, and tasks`.
const PERSISTENCE_SECTION =
    \\## Memory, plans, and tasks
    \\
    \\Memory is for what a future conversation will need, not for what matters only in this one. To agree an approach with the user before non-trivial implementation work, use a plan; when your approach changes, update the plan instead of saving a memory. To split the current work into steps and track progress, use tasks.
    \\
;

// MEMORY_FRONTMATTER_EXAMPLE: the file template. `name`, `description` and
// `type` are the field names memory.zig parses; the `{{...}}` placeholders are
// shown to the model as a fill-in template.
pub const MEMORY_FRONTMATTER_EXAMPLE =
    \\```markdown
    \\---
    \\name: {{short name for the memory}}
    \\description: {{one line on what it holds; later conversations use it to judge relevance, so be specific}}
    \\type: {{one of: user, feedback, project, reference}}
    \\---
    \\
    \\{{the memory itself; for feedback and project, the rule or fact first, then **Why:** and **How to apply:** lines}}
    \\```
;

// ---------------------------------------------------------------------------
// Public builders
// ---------------------------------------------------------------------------

/// Build the full memory taxonomy + save-instruction section. `memory_dir` is
/// the resolved auto-memory directory (from memory_gate.getAutoMemPath); it is
/// substituted into the "system at <dir>" line and the search section so the
/// path is never hardcoded to `~/.claude`.
///
/// Caller owns the returned slice.
pub fn buildMemoryLines(allocator: std.mem.Allocator, memory_dir: []const u8) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();

    const w = out.writer();

    // Header + intro, then the save protocol, the four types, the exclusions,
    // how to use what is stored, and how memory relates to plans and tasks.
    //
    // Provenance: the intro (memdir.ts:236-243) and the two-step save text
    // (memdir.ts:218-234) were originally ported from Claude Code. Replaced
    // on 2026-12-24 with original zcode text written from a functional
    // description; see PROVENANCE.md. The section order is zcode's own.
    try w.print(
        "# auto memory\n" ++
            "\n" ++
            "You keep a file-based memory at `{s}` that lasts from one conversation to the next. " ++ DIR_EXISTS_GUIDANCE ++ "\n" ++
            "\n" ++
            "Add to it as you go, so that a later conversation knows who the user is, how they like to work with you, which behaviours to repeat or avoid, and the background of the work they bring.\n" ++
            "\n" ++
            "When the user asks you to remember something, save it right away under the type that fits best. When they ask you to forget something, find that entry and delete it.\n" ++
            "\n",
        .{memory_dir},
    );

    try w.print(
        "## Saving a memory\n" ++
            "\n" ++
            "It takes two steps.\n" ++
            "\n" ++
            "1. Write the memory to a file of its own, such as `user_role.md` or `feedback_testing.md`, starting with this frontmatter:\n" ++
            "\n" ++
            MEMORY_FRONTMATTER_EXAMPLE ++ "\n" ++
            "\n" ++
            "2. Add a pointer line for it to `" ++ ENTRYPOINT_NAME ++ "`. That file is an index, not a memory: no frontmatter, one line per entry, each under about 150 characters, in the form `- [Title](file.md) - one-line hook`. Never put the content of a memory into `" ++ ENTRYPOINT_NAME ++ "` itself.\n" ++
            "\n" ++
            "`" ++ ENTRYPOINT_NAME ++ "` is loaded into every conversation and cut off after {d} lines, so keep it short. Keep each file's name, description, and type in step with its content. Group memories by topic, not by date. Correct or delete memories that turn out to be wrong or outdated. Before writing a new memory, look for an existing one to update, so there are no duplicates.\n" ++
            "\n",
        .{MAX_ENTRYPOINT_LINES},
    );

    try w.writeAll(TYPES_SECTION_INDIVIDUAL);
    try w.writeAll(WHAT_NOT_TO_SAVE_SECTION);
    try w.writeAll("\n");
    try w.writeAll(USING_MEMORY_SECTION);
    try w.writeAll("\n");
    try w.writeAll(PERSISTENCE_SECTION);
    try w.writeAll("\n");

    const search = try buildSearchingPastContextSection(allocator, memory_dir);
    defer allocator.free(search);
    try w.writeAll(search);

    return out.toOwnedSlice();
}

/// The compact memory block a HEADLESS (`-p` / SDK) turn carries instead of
/// `buildMemoryLines`.
///
/// bench-r10 (a): the full block above is ~14 KB of every single request --
/// a third of zcode's 43.5 KB system prompt, measured against a loopback
/// stand-in that records sizes only. Almost all of it teaches the model to
/// NOTICE things across a conversation: four `<type>` entries with ten worked
/// `user:`/`assistant:` exchanges, when to access a memory, how memory
/// relates to plans and tasks, how to search past context. A `-p` run has no
/// conversation to notice across and no past context to search -- it is one
/// prompt, a few turns, and an exit.
///
/// What a headless run CAN still do is honour an explicit "remember this", so
/// everything needed to write a correct memory file stays: the directory, the
/// four type names, the exclusions (which hold "even when the user explicitly
/// asks"), the frontmatter template, the two-step save, and the staleness
/// caveat. Nothing is dropped that changes whether a memory the model does
/// write is well-formed; what is dropped is the coaching that only pays off
/// over a long interactive session.
///
/// The always-loaded `MEMORY.md` index is NOT part of this block -- it is
/// rendered separately by `prompt_helpers.renderMemoryIndex` and reaches a
/// headless turn unchanged, so recall is untouched.
///
/// Caller owns the returned slice.
///
/// Provenance: this block's first two sentences repeated the ported intro of
/// `buildMemoryLines` word for word; on 2026-12-24 they were replaced with the
/// same original wording that function now uses. The rest is zcode's own
/// bench-r10 condensation.
pub fn buildMemoryLinesCompact(allocator: std.mem.Allocator, memory_dir: []const u8) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();

    const w = out.writer();
    try w.print(
        "# auto memory\n" ++
            "\n" ++
            "You keep a file-based memory at `{s}` that lasts from one conversation to the next. " ++ DIR_EXISTS_GUIDANCE ++ "\n" ++
            "\n" ++
            "When the user asks you to remember something, save it right away under the type that fits best. When they ask you to forget something, find that entry and delete it. Otherwise save only what a future conversation could not work out for itself.\n" ++
            "\n",
        .{memory_dir},
    );

    try w.writeAll(
        \\Types: `user` (their role, goals and expertise, so future work can be pitched for them), `feedback` (guidance they gave about how to work -- a correction OR a confirmed non-obvious choice), `project` (goals, decisions, incidents and deadlines behind the work, with relative dates converted to absolute), `reference` (where something lives in an external system).
        \\
        \\Do NOT save what the current project state already answers: code patterns, conventions, architecture, file paths or structure; git history or who-changed-what; debugging recipes; anything already in a CLAUDE.md; or ephemeral task state. These exclusions hold even when the user asks you to save such a thing.
        \\
        \\
    );

    try w.print(
        "Saving is two steps. **Step 1** -- write the memory to its own file (e.g. `user_role.md`) with this frontmatter:\n" ++
            "\n" ++
            MEMORY_FRONTMATTER_EXAMPLE ++ "\n" ++
            "\n" ++
            "**Step 2** -- add a pointer to it in `" ++ ENTRYPOINT_NAME ++ "`, which is an index and not a memory: one line per entry, under ~150 characters, `- [Title](file.md) - one-line hook`, no frontmatter. Never write memory content directly into `" ++ ENTRYPOINT_NAME ++ "`. Update or remove an existing memory rather than writing a duplicate.\n" ++
            "\n" ++
            "A memory that names a file, function or flag is a claim about when it was written, not about now: check it still exists before recommending it, and trust what you observe this turn over what you recall.\n",
        .{},
    );

    return out.toOwnedSlice();
}

/// Build the `## Finding older context` section (formerly `## Searching past
/// context`).
///
/// bench-r14: this used to emit `Grep with pattern=... path=<dir>
/// glob="*.md"`. `Grep` is out of the documented default tool set on macOS,
/// Linux and WSL, and this section ships in the memory block of every turn
/// that has one, so it named a schema the request need not carry -- the same
/// defect `core/prompt_helpers.zig`'s "a prompt zcode always sends may not
/// tell the model to call a deferred tool" invariant guards. The instruction
/// is about the search, so it gives the shell form, which every session can
/// run (`Bash` is on the advertised floor), and defers to a dedicated
/// content-search tool when the session has one.
///
/// The reference gates this on the `tengu_coral_fern` GrowthBook flag; zcode
/// has no GrowthBook, so it is always included (the flag becomes always-on, per
/// the phase's out-of-scope notes).
///
/// Provenance: originally ported from memdir.ts:375-407
/// (`buildSearchingPastContextSection`). Replaced on 2026-12-24 with original
/// zcode text written from a functional description; the grep command line is
/// kept because it is the instruction itself. See PROVENANCE.md.
///
/// Caller owns the returned slice.
pub fn buildSearchingPastContextSection(allocator: std.mem.Allocator, memory_dir: []const u8) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();

    try out.writer().print(
        "## Finding older context\n" ++
            "\n" ++
            "To look for something from earlier sessions, search the topic files in your memory directory:\n" ++
            "```\n" ++
            "grep -rn \"<search term>\" \"{s}\" --include='*.md'\n" ++
            "```\n" ++
            "Run it through Bash, or give the same term, path and `*.md` filter to a dedicated content-search tool if this session has loaded one.\n" ++
            "Search for specific strings such as error messages, file paths, or function names, not broad keywords.\n",
        .{memory_dir},
    );

    return out.toOwnedSlice();
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "buildMemoryLines contains the four type names and key section markers" {
    const a = testing.allocator;
    const out = try buildMemoryLines(a, "/tmp/zcode-test/memory");
    defer a.free(out);

    // The closed four-type taxonomy, one subsection per type.
    try testing.expect(std.mem.indexOf(u8, out, "## Memory types") != null);
    for ([_][]const u8{ "### `user`", "### `feedback`", "### `project`", "### `reference`" }) |heading| {
        try testing.expect(std.mem.indexOf(u8, out, heading) != null);
    }
    try testing.expect(std.mem.indexOf(u8, out, "`type:` field") != null);
    // feedback/project bodies carry the Why / How to apply structure, and
    // project memories convert relative dates.
    try testing.expect(std.mem.indexOf(u8, out, "**Why:**") != null);
    try testing.expect(std.mem.indexOf(u8, out, "**How to apply:**") != null);
    try testing.expect(std.mem.indexOf(u8, out, "absolute") != null);

    // The save protocol: own file + frontmatter, then a one-line pointer in
    // the index, which is never itself a memory.
    try testing.expect(std.mem.indexOf(u8, out, "## Saving a memory") != null);
    try testing.expect(std.mem.indexOf(u8, out, "two steps") != null);
    try testing.expect(std.mem.indexOf(u8, out, "`- [Title](file.md) - one-line hook`") != null);
    try testing.expect(std.mem.indexOf(u8, out, "index, not a memory") != null);
    try testing.expect(std.mem.indexOf(u8, out, "cut off after 200 lines") != null);
    try testing.expect(std.mem.indexOf(u8, out, "no duplicates") != null);

    // Exclusions, which hold even against an explicit request.
    try testing.expect(std.mem.indexOf(u8, out, "## Never save these") != null);
    try testing.expect(std.mem.indexOf(u8, out, "even when the user explicitly asks") != null);

    // Reading memory: the must-read trigger, the ignore rule, staleness.
    try testing.expect(std.mem.indexOf(u8, out, "You must read them") != null);
    try testing.expect(std.mem.indexOf(u8, out, "as if MEMORY.md were empty") != null);
    try testing.expect(std.mem.indexOf(u8, out, "trust what you see") != null);
    try testing.expect(std.mem.indexOf(u8, out, "## Memory, plans, and tasks") != null);
    try testing.expect(std.mem.indexOf(u8, out, "## Finding older context") != null);

    // The zcode-only `rule`/`always` categories must NOT leak into the
    // taxonomy text (parity-shaped four-type teaching only).
    try testing.expect(std.mem.indexOf(u8, out, "### `rule`") == null);
    try testing.expect(std.mem.indexOf(u8, out, "### `always`") == null);
}

test "buildMemoryLines output contains no em dash or en dash bytes" {
    const a = testing.allocator;
    const out = try buildMemoryLines(a, "/tmp/zcode-test/memory");
    defer a.free(out);

    // U+2014 EM DASH  -> UTF-8 0xE2 0x80 0x94
    // U+2013 EN DASH  -> UTF-8 0xE2 0x80 0x93
    // U+2192 RIGHTWARDS ARROW -> UTF-8 0xE2 0x86 0x92 (reference uses these too)
    const em_dash = "\xE2\x80\x94";
    const en_dash = "\xE2\x80\x93";
    const right_arrow = "\xE2\x86\x92";
    try testing.expect(std.mem.indexOf(u8, out, em_dash) == null);
    try testing.expect(std.mem.indexOf(u8, out, en_dash) == null);
    try testing.expect(std.mem.indexOf(u8, out, right_arrow) == null);
}

test "buildMemoryLines substitutes the resolved memory dir (not ~/.claude)" {
    const a = testing.allocator;
    const dir = "/Users/x/.zcode/memory";
    const out = try buildMemoryLines(a, dir);
    defer a.free(out);

    // The supplied dir appears in both the header line and the search section.
    try testing.expect(std.mem.indexOf(u8, out, dir) != null);
    // It must not hardcode the reference default.
    try testing.expect(std.mem.indexOf(u8, out, "~/.claude") == null);
    // And the search section must reference it as the searched path.
    const needle = "\"" ++ dir ++ "\" --include='*.md'";
    try testing.expect(std.mem.indexOf(u8, out, needle) != null);
}

test "buildSearchingPastContextSection names a route every session has" {
    // bench-r14: the emitted form used to be `Grep with pattern=...`, which
    // on macOS, Linux and WSL named a tool the request need not carry. The
    // shell form works in every session, and the sentence after it is what
    // redirects a session that does have a content-search tool.
    const a = testing.allocator;
    const out = try buildSearchingPastContextSection(a, "/m/dir");
    defer a.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "## Finding older context") != null);
    try testing.expect(std.mem.indexOf(u8, out, "grep -rn \"<search term>\" \"/m/dir\" --include='*.md'") != null);
    try testing.expect(std.mem.indexOf(u8, out, "dedicated content-search tool") != null);
    // And it names neither withdrawn tool as an identifier.
    const tool_schemas = @import("../tools/tool_schemas.zig");
    try testing.expect(!tool_schemas.namesToolIdentifier(out, "Grep"));
    try testing.expect(!tool_schemas.namesToolIdentifier(out, "Glob"));
}

// ---------------------------------------------------------------------------
// truncateEntrypoint tests (memory-04 + memory-11).
// ---------------------------------------------------------------------------

test "truncateEntrypoint line-truncates a 201-line input and names the line cap" {
    const a = testing.allocator;
    // 201 short lines -> over the 200-line cap, under the byte cap.
    var sb = std_io.StringBuilder.init(a);
    defer sb.deinit();
    var i: usize = 0;
    while (i < 201) : (i += 1) {
        try sb.writer().print("line{d}\n", .{i});
    }
    const input = sb.items();

    const t = try truncateEntrypoint(a, input);
    defer a.free(t.content);

    try testing.expect(t.was_line_truncated);
    try testing.expect(!t.was_byte_truncated);
    // The trimmed input has 201 lines (trailing newline is trimmed away, so the
    // final segment is "line200" -> 201 segments).
    try testing.expectEqual(@as(usize, 201), t.line_count);
    // Warning names the line cap.
    try testing.expect(std.mem.indexOf(u8, t.content, "201 lines, over the 200-line limit") != null);
    // ...says the index was only partly loaded and how to fix it.
    try testing.expect(std.mem.indexOf(u8, t.content, "Only the beginning was loaded") != null);
    try testing.expect(std.mem.indexOf(u8, t.content, "topic files") != null);
    // The kept body holds line0 but not line200 (line-truncated to 200).
    try testing.expect(std.mem.indexOf(u8, t.content, "line0\n") != null);
    try testing.expect(std.mem.indexOf(u8, t.content, "line200") == null);
}

test "truncateEntrypoint byte-truncates a single 30000-byte line and names the byte cap" {
    const a = testing.allocator;
    const line = try a.alloc(u8, 30_000);
    defer a.free(line);
    @memset(line, 'x');

    const t = try truncateEntrypoint(a, line);
    defer a.free(t.content);

    try testing.expect(t.was_byte_truncated);
    try testing.expect(!t.was_line_truncated);
    try testing.expectEqual(@as(usize, 1), t.line_count);
    try testing.expectEqual(@as(usize, 30_000), t.byte_count);
    // Byte-only warning names the byte cap and the "too long" phrasing.
    try testing.expect(std.mem.indexOf(u8, t.content, "entries are too long") != null);
    try testing.expect(std.mem.indexOf(u8, t.content, "over the 24.4KB limit") != null);
    // No em dash in the warning (plain hyphen only).
    try testing.expect(std.mem.indexOf(u8, t.content, "\xE2\x80\x94") == null);
}

test "truncateEntrypoint over both caps gets the combined warning" {
    const a = testing.allocator;
    // 300 lines, each 200 bytes -> over 200 lines AND over 25000 bytes.
    var sb = std_io.StringBuilder.init(a);
    defer sb.deinit();
    var i: usize = 0;
    while (i < 300) : (i += 1) {
        var pad: [199]u8 = undefined;
        @memset(&pad, 'a');
        try sb.writer().print("{s}\n", .{pad});
    }
    const input = sb.items();

    const t = try truncateEntrypoint(a, input);
    defer a.free(t.content);

    try testing.expect(t.was_line_truncated);
    try testing.expect(t.was_byte_truncated);
    // Combined reason: "<n> lines and <size>, over both limits".
    try testing.expect(std.mem.indexOf(u8, t.content, "lines and ") != null);
    try testing.expect(std.mem.indexOf(u8, t.content, "over both limits") != null);
    // Combined form must NOT use either single-cap phrasing.
    try testing.expect(std.mem.indexOf(u8, t.content, "-line limit") == null);
    try testing.expect(std.mem.indexOf(u8, t.content, "entries are too long") == null);
}

test "truncateEntrypoint under both caps returns trimmed content with no warning" {
    const a = testing.allocator;
    const input = "  \n# Index\n- [foo](foo.md) - a hook\n- [bar](bar.md) - another\n\n  ";

    const t = try truncateEntrypoint(a, input);
    defer a.free(t.content);

    try testing.expect(!t.was_line_truncated);
    try testing.expect(!t.was_byte_truncated);
    // Trimmed: leading/trailing whitespace gone.
    try testing.expectEqualStrings("# Index\n- [foo](foo.md) - a hook\n- [bar](bar.md) - another", t.content);
    // No warning marker.
    try testing.expect(std.mem.indexOf(u8, t.content, "> WARNING:") == null);
}

test "truncateEntrypoint byte truncation cuts at a newline boundary" {
    const a = testing.allocator;
    // Build content over 25000 bytes made of fixed 100-byte lines so a newline
    // exists before the cap. After the cut, the content must end at a newline
    // boundary (no severed line).
    var sb = std_io.StringBuilder.init(a);
    defer sb.deinit();
    var i: usize = 0;
    while (i < 300) : (i += 1) {
        var pad: [99]u8 = undefined;
        @memset(&pad, 'z');
        try sb.writer().print("{s}\n", .{pad});
    }
    const input = sb.items();

    const t = try truncateEntrypoint(a, input);
    defer a.free(t.content);

    try testing.expect(t.was_byte_truncated);
    // The body is everything before the appended "\n\n> WARNING:" marker.
    const warn_idx = std.mem.indexOf(u8, t.content, "\n\n> WARNING:").?;
    const body = t.content[0..warn_idx];
    // The cut happened at a '\n' boundary, so the last kept byte is part of a
    // complete 99-'z' line: the byte just before the cut index was '\n', i.e.
    // the body ends with a full "zzz...z" run, not a partial then no newline.
    // Concretely: body length is a multiple of 100 minus the trailing newline
    // that lastIndexOf landed on, so the final char is 'z'.
    try testing.expect(body.len > 0);
    try testing.expectEqual(@as(u8, 'z'), body[body.len - 1]);
    // And the cut index in the original sits on a newline: body's length should
    // mark a position where input had '\n'.
    try testing.expectEqual(@as(u8, '\n'), input[body.len]);
}
