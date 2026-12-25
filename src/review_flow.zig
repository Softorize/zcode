const std = @import("std");

pub const usage = "usage: /review [working|commit <sha>|branch <base>] or `zcode review [working|commit <sha>|branch <base>]`";

pub fn buildPrompt(allocator: std.mem.Allocator, subject: ?[]const u8) ![]u8 {
    const raw = std.mem.trim(u8, subject orelse "", " \t\r\n");
    if (raw.len == 0 or eqlIgnoreCase(raw, "working") or eqlIgnoreCase(raw, "uncommitted")) {
        return allocator.dupe(
            u8,
            "Review the current uncommitted repository changes.\n" ++
                "Use read-only tools only.\n" ++
                "Prioritize bugs, regressions, missing tests, risky assumptions, and behavior changes.\n" ++
                "Findings must come first, ordered by severity.\n" ++
                "If there are no findings, say that explicitly and mention residual testing gaps.\n" ++
                "Use GitDiff and GitLog as source of truth for changed code.\n",
        );
    }

    if (std.mem.startsWith(u8, raw, "commit ")) {
        const commit = std.mem.trim(u8, raw["commit ".len..], " \t");
        if (commit.len == 0) return error.InvalidReviewTarget;
        return std.fmt.allocPrint(
            allocator,
            "Review commit {s}.\n" ++
                "Use read-only tools only.\n" ++
                "Prioritize bugs, regressions, missing tests, risky assumptions, and behavior changes.\n" ++
                "Findings must come first, ordered by severity.\n" ++
                "Use GitDiff and GitLog as source of truth for changed code.\n",
            .{commit},
        );
    }

    if (std.mem.startsWith(u8, raw, "branch ")) {
        const base = std.mem.trim(u8, raw["branch ".len..], " \t");
        if (base.len == 0) return error.InvalidReviewTarget;
        return std.fmt.allocPrint(
            allocator,
            "Review the current branch against base branch {s}.\n" ++
                "Use read-only tools only.\n" ++
                "Prioritize bugs, regressions, missing tests, risky assumptions, and behavior changes.\n" ++
                "Findings must come first, ordered by severity.\n" ++
                "Use GitDiff and GitLog as source of truth for changed code.\n",
            .{base},
        );
    }

    return error.InvalidReviewTarget;
}

/// Build the prompt formerly used by /security-review: a focused review of
/// the current branch's changes against origin/HEAD for HIGH-CONFIDENCE
/// vulnerabilities. The reference builds its version as a Markdown template
/// with shell substitution (`!git diff`); zcode lists the git commands so the
/// agent loop runs them as tool calls with its own sandbox policy.
///
/// Provenance: the text originally mirrored Claude Code's security-review
/// command prompt (senior-security-engineer framing, objective, rules,
/// categories, output format). Replaced on 2026-12-24 with original zcode text
/// written from a functional description of the prompt; see PROVENANCE.md.
///
/// bundled-skills-04: superseded as the live /security-review path -- that
/// command now routes through the "security-review" bundled skill
/// (bundled_skills.zig), which adds the phased sub-task methodology, HARD
/// EXCLUSIONS list, and a real allowed-tools restriction (no Write/Edit) this
/// single-pass prompt never had. Kept here (unused in production, exercised
/// only by its own test below) as a smaller alternative for a caller that
/// wants the simpler prompt without the Skill system.
pub fn buildSecurityReviewPrompt(allocator: std.mem.Allocator) ![]u8 {
    return allocator.dupe(u8, "Review the changes on this branch for security problems, and only for security problems.\n\n" ++
        "Start by collecting the git context with read-only commands:\n" ++
        "  - `git status` for the state of the working tree\n" ++
        "  - `git diff --name-only origin/HEAD...` for the files this branch touches\n" ++
        "  - `git log --no-decorate origin/HEAD...` for the commits on this branch\n" ++
        "  - `git diff origin/HEAD...` for the full diff against origin/HEAD\n\n" ++
        "SCOPE: report HIGH-CONFIDENCE vulnerabilities that someone could really exploit and that this branch introduces. Problems that were already there before the branch are out of scope, and so is general code quality.\n\n" ++
        "RULES:\n" ++
        "1. Report a finding only when you are more than 80% sure it can be exploited.\n" ++
        "2. Drop theoretical issues, style points and anything with little impact.\n" ++
        "3. Put first what could give an attacker access they should not have, expose data, or take over the system.\n" ++
        "4. EXCLUSIONS: never report denial of service or resource exhaustion, secrets stored on disk, or missing rate limiting.\n\n" ++
        "WHAT TO LOOK FOR:\n" ++
        "  Injection through input: SQL/NoSQL/command, XXE, template and path-traversal injection.\n" ++
        "  Authentication and authorization: bypasses, privilege escalation, session handling, JWT mistakes.\n" ++
        "  Cryptography and secrets: hardcoded keys, weak algorithms, poor key storage, weak randomness, skipped certificate checks.\n" ++
        "  Code execution: unsafe deserialization (pickle, YAML), eval, and reflected, stored or DOM XSS.\n" ++
        "  Data exposure: sensitive values in logs, careless PII handling, APIs that leak data, debug output left on.\n\n" ++
        "REPORT: findings first, most severe first (critical, then high, medium, low). For each one give:\n" ++
        "  - the file:line in the diff\n" ++
        "  - the vulnerability, in one sentence\n" ++
        "  - how it could be exploited, in one sentence\n" ++
        "  - the fix, in one sentence\n\n" ++
        "With no findings, say so plainly and name any category you could not check fully (for example `could not verify X because the diff does not touch it`).\n");
}

const eqlIgnoreCase = @import("core/parse_helpers.zig").eqlIgnoreCase;

const testing = std.testing;

test "buildPrompt defaults to working review" {
    const prompt = try buildPrompt(testing.allocator, null);
    defer testing.allocator.free(prompt);
    try testing.expect(std.mem.indexOf(u8, prompt, "uncommitted") != null);
}

test "buildPrompt supports commit and branch targets" {
    const commit_prompt = try buildPrompt(testing.allocator, "commit abc123");
    defer testing.allocator.free(commit_prompt);
    try testing.expect(std.mem.indexOf(u8, commit_prompt, "abc123") != null);

    const branch_prompt = try buildPrompt(testing.allocator, "branch main");
    defer testing.allocator.free(branch_prompt);
    try testing.expect(std.mem.indexOf(u8, branch_prompt, "main") != null);
}

test "buildSecurityReviewPrompt covers git context and categories" {
    const prompt = try buildSecurityReviewPrompt(testing.allocator);
    defer testing.allocator.free(prompt);
    try testing.expect(std.mem.indexOf(u8, prompt, "only for security problems") != null);
    try testing.expect(std.mem.indexOf(u8, prompt, "git diff origin/HEAD") != null);
    try testing.expect(std.mem.indexOf(u8, prompt, "HIGH-CONFIDENCE") != null);
    try testing.expect(std.mem.indexOf(u8, prompt, "more than 80% sure") != null);
    try testing.expect(std.mem.indexOf(u8, prompt, "SQL/NoSQL/command") != null);
    try testing.expect(std.mem.indexOf(u8, prompt, "EXCLUSIONS") != null);
    try testing.expect(std.mem.indexOf(u8, prompt, "file:line") != null);
}
