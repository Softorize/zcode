const std = @import("std");
const env = @import("env.zig");
const skill_types = @import("skill_types.zig");

pub const BundledSkill = struct {
    name: []const u8,
    description: []const u8,
    prompt_template: []const u8,
    /// skills-13: alternate invocation names. Defaults to empty; a bundled skill
    /// may list short aliases (e.g. `ci` for `commit`) that `findByName` accepts.
    aliases: []const []const u8 = &.{},
    /// Per-skill gate (skills-15 stub). Returns whether the skill should be
    /// registered in the live skill set. Defaults to always-on; an opt-in skill
    /// like `skillify` supplies a function that checks a config flag / env var
    /// so it stays hidden unless the user explicitly enables authoring. Mirrors
    /// the reference's per-skill feature gating (bundledSkills isEnabled).
    enabled: *const fn () bool = alwaysEnabled,
    /// bundled-skills-03: short label for a slash-command/skill menu. Falls
    /// back to `description` when empty (see `menuDescriptionOf`). Mirrors the
    /// reference's per-skill `menuDescription`.
    menu_description: []const u8 = "",
    /// bundled-skills-03: surfaced ahead of `description` in the model-awareness
    /// listing (skill_listing.zig summaryOf) so the model knows when to reach
    /// for this skill. Mirrors the reference's `whenToUse`.
    when_to_use: []const u8 = "",
    /// bundled-skills-03/17: `$ARGUMENTS` usage hint (e.g.
    /// "[--fix] [<pr#>|<branch>|<path>]"). Mirrors the reference `argumentHint`.
    argument_hint: []const u8 = "",
    /// bundled-skills-03/04/12/19: tools auto-allowed while the skill runs.
    /// Empty = no restriction beyond the session's normal permission gate.
    /// Mirrors the reference `allowedTools`.
    allowed_tools: []const []const u8 = &.{},
    /// bundled-skills-17: tools explicitly denied while the skill runs (ignored
    /// when `allowed_tools` is non-empty). Mirrors the reference `disallowedTools`.
    disallowed_tools: []const []const u8 = &.{},
    /// Whether a user can invoke this skill directly (`/name`). Defaults on.
    user_invocable: bool = true,
    /// bundled-skills-missed-226/228: whether the MODEL may self-invoke this
    /// skill via `Skill(action="run")`. A menu-only skill (e.g.
    /// run-skill-generator, design-sync in the reference) sets this true so it
    /// is reachable only by explicit user invocation.
    disable_model_invocation: bool = false,
    /// Model / effort overrides applied for the duration of the skill; "" means
    /// inherit the session's current value.
    model: []const u8 = "",
    effort: []const u8 = "",
    /// inline (expand into the current conversation) or fork (isolated
    /// sub-agent). Mirrors the reference `context`.
    context: skill_types.SkillContext = .inline_skill,
};

fn alwaysEnabled() bool {
    return true;
}

/// Authoring opt-in gate for the `skillify` skill. Off by default; the user
/// turns it on with ZCODE_ENABLE_SKILLIFY=1 (truthy per core/env.zig) so the
/// authoring tool is not surfaced to every user unprompted.
fn skillifyEnabled() bool {
    return env.isEnvTruthy("ZCODE_ENABLE_SKILLIFY");
}

/// `CLAUDE_CODE_DISABLE_CRON`: "The `/loop` skill and `CronCreate` become
/// unavailable" (env-vars reference). `/loop`'s whole body is instructions for
/// arming a `CronCreate` job, so a session where that tool is gone
/// (`agent_tools.ToolRemoval`) must not be offered the skill that calls it --
/// the skills-15 `enabled` gate is read both by the listing the model sees and
/// by the registry `/loop` resolves through (`core/skills.zig`), so one gate
/// closes both.
fn loopEnabled() bool {
    return !@import("cron.zig").cronDisabled();
}

/// All bundled skills available out of the box.
pub const skills = [_]BundledSkill{
    .{
        // Provenance: this skill's name and listing text came from Claude
        // Code's bundled skill of the same name (the description, menu label
        // and when-to-use were ported, some verbatim; the body followed the
        // reference's steps). On 2026-12-24 the description, menu label,
        // when-to-use and body were replaced with original zcode text written
        // from a functional description; see PROVENANCE.md. The name,
        // aliases, argument hint, allowed tools and gates are unchanged.
        .name = "simplify",
        .description = "Review changed code for duplication, quality and waste, then fix what you find",
        .prompt_template =
        \\Go through every file this change touches and clean it up.
        \\
        \\Start with git diff to see the change. Then check three things:
        \\1. Reuse: new code doing what an existing helper or utility already does
        \\2. Quality: duplicated state, copy-pasted blocks, abstractions that leak, comments that add nothing
        \\3. Efficiency: work that need not happen, missed chances for concurrency, leaks, operations broader than needed
        \\
        \\Fix each real problem in place and ignore false alarms. Finish with a short list of what you fixed.
        ,
    },
    .{
        // bundled-skills-19: 2.1.261 semantics for "debug" are session/harness
        // log diagnosis (read-only: turn on debug logging and investigate why
        // the harness itself misbehaved -- hooks not firing, MCP not
        // connecting, a tool erroring), NOT fixing a bug in the user's code.
        // The old zcode "debug" content (root-cause-and-fix-the-code) survives
        // under the distinct name "fix-bug" below.
        // Provenance: this skill's name and listing text came from Claude
        // Code's bundled skill of the same name (the description, menu label
        // and when-to-use were ported, some verbatim; the body followed the
        // reference's steps). On 2026-12-24 the description, menu label,
        // when-to-use and body were replaced with original zcode text written
        // from a functional description; see PROVENANCE.md. The name,
        // aliases, argument hint, allowed tools and gates are unchanged.
        .name = "debug",
        .description = "Switch on debug logs and find the fault",
        .when_to_use = "a hook does not fire, an MCP server fails to connect, a tool call fails for no clear reason, or the session itself (not the user's code) behaves wrongly",
        .allowed_tools = &.{ "Read", "Grep", "Glob" },
        .prompt_template =
        \\The problem to diagnose is in this session or the harness, not in the user's application code. Work through it like this:
        \\
        \\1. Switch on debug logging for the session so the next attempt records detail. Use the -d/--debug flag or the ZCODE_DEBUG variable; /doctor and the CLI --help output show which switch this build has.
        \\2. Make the problem happen again and keep the debug log or error output it produces.
        \\3. Read the log with Read and Grep and find the part that failed: hook dispatch, the MCP connection, tool-call handling, permission checks, config loading, or something else.
        \\4. Settle on the root cause from what the log shows, not from a guess.
        \\5. Report the cause and where it shows in the log. This skill only reads, so leave the fix to the user or a later turn instead of editing files.
        ,
    },
    .{
        // Renamed from the old bundled "debug" skill so the name "debug" is
        // free for the reference's session/log-diagnosis meaning above.
        //
        // Provenance: no port marker, and the text predates the public history
        // (the 2026-08-20 initial import is squashed), so its origin could not
        // be checked. Description and body were replaced on 2026-12-24 with
        // original zcode text written from a functional description, as a
        // precaution; see PROVENANCE.md.
        .name = "fix-bug",
        .description = "Find and fix the root cause of a failing test, build error or runtime fault",
        .when_to_use = "a test, build, or runtime error needs a root-cause fix in the code",
        .prompt_template =
        \\Track down the cause of this failure and fix it in the code.
        \\1. Start from the evidence: the error message, stack trace or failing test output.
        \\2. Follow the code path that leads there until you reach the real cause, not just the place it shows up.
        \\3. Fix it at the cause, then rerun what failed to show that it passes now.
        \\
        \\A patch that only hides the symptom is not a fix.
        ,
    },
    .{
        // bundled-skills-05: renamed from the old static "review" to the
        // reference's "code-review"; "review" kept as a legacy alias so
        // existing muscle memory (/review, Skill(name="review")) still
        // resolves. Effort levels are documented for the model rather than
        // parsed here (they select the model/agent doing the reviewing, which
        // is a session-level choice); --fix/--comment and the trailing
        // <pr#>|<branch>|<path> target ARE parsed, by `parseCodeReviewArgs`
        // below, and skills.zig's renderRun special-cases this skill's name to
        // use the parsed result instead of the generic opaque-args path.
        // Provenance: this skill's name and listing text came from Claude
        // Code's bundled skill of the same name (the description, menu label
        // and when-to-use were ported, some verbatim; the body followed the
        // reference's steps). On 2026-12-24 the description, menu label,
        // when-to-use and body were replaced with original zcode text written
        // from a functional description; see PROVENANCE.md. The name,
        // aliases, argument hint, allowed tools and gates are unchanged.
        .name = "code-review",
        .description = "Check a diff, PR, branch or path for bugs and cleanups",
        .when_to_use = "a change needs looking over before it lands: bugs, cleanups, or a second opinion on a diff, PR, branch or path",
        .argument_hint = "[--fix] [--comment] [<pr#>|<branch>|<path>]",
        .aliases = &.{"review"},
        .prompt_template =
        \\Review the current diff, or the PR, branch or path given as the target. Look for:
        \\1. Bugs and logic mistakes
        \\2. Security holes (injection, path traversal, leaks)
        \\3. Memory-safety problems
        \\4. Missing or wrong error handling
        \\5. Performance problems
        \\6. Tests that should exist and do not
        \\
        \\Give each finding a file, a line, a severity, what is wrong and how to fix it. Stick to real defects and leave style alone.
        \\
        \\The additional task context below may set two flags. With fix: true, apply your findings to the working tree once the review is done, skipping false alarms. With comment: true and a PR as the target, post the findings as inline review comments on the PR (for example with `gh pr comment` or `gh pr review --comment`) rather than only printing them.
        ,
    },
    .{
        // Provenance: no port marker, and the text predates the public history
        // (the 2026-08-20 initial import is squashed), so its origin could not
        // be checked. Description and body were replaced on 2026-12-24 with
        // original zcode text written from a functional description, as a
        // precaution; see PROVENANCE.md.
        .name = "commit",
        .description = "Write a commit message for the current changes and commit them",
        .prompt_template =
        \\Commit the current work with a clear message.
        \\1. Check git status and git diff to see exactly what changed.
        \\2. Stage only the files that belong to this change, never everything by default.
        \\3. Write a short message that says what the change does and why, then commit.
        \\4. Show the commit you made.
        ,
    },
    .{
        // Provenance: no port marker, and the text predates the public history
        // (the 2026-08-20 initial import is squashed), so its origin could not
        // be checked. Description and body were replaced on 2026-12-24 with
        // original zcode text written from a functional description, as a
        // precaution; see PROVENANCE.md.
        .name = "test",
        .description = "Run the test suite and fix what fails",
        .prompt_template =
        \\Run this project's tests and get them passing.
        \\1. Work out how the project runs its tests, from files such as build.zig, Makefile, package.json or Cargo.toml.
        \\2. Run them and read the output of anything that fails.
        \\3. Find the cause of each failure and fix it.
        \\4. Run the suite again to confirm it passes.
        ,
    },
    .{
        // Provenance: no port marker, and the text predates the public history
        // (the 2026-08-20 initial import is squashed), so its origin could not
        // be checked. Description and body were replaced on 2026-12-24 with
        // original zcode text written from a functional description, as a
        // precaution; see PROVENANCE.md.
        .name = "plan",
        .description = "Write a step-by-step implementation plan for a task",
        .prompt_template =
        \\Produce an implementation plan for this task.
        \\1. Read the code involved until you understand how it works today.
        \\2. Note what the change depends on, what could go wrong, and the edge cases.
        \\3. Weigh more than one approach and say why you chose yours.
        \\4. Lay out the steps: the files to change, the changes themselves, and how they will be tested.
        \\5. Check the plan for gaps before handing it over.
        \\
        \\Explore agents can investigate several areas in parallel.
        ,
    },
    .{
        // Provenance: this skill's name and listing text came from Claude
        // Code's bundled skill of the same name (the description, menu label
        // and when-to-use were ported, some verbatim; the body followed the
        // reference's steps). On 2026-12-24 the description, menu label,
        // when-to-use and body were replaced with original zcode text written
        // from a functional description; see PROVENANCE.md. The name,
        // aliases, argument hint, allowed tools and gates are unchanged.
        .name = "skillify",
        .description = "Turn the repeatable process from this session into a reusable skill (SKILL.md)",
        .enabled = skillifyEnabled,
        .prompt_template =
        \\Capture the process this session repeated as a skill the user can reuse, stored as a SKILL.md file. Go step by step:
        \\
        \\1. ANALYZE: Look back over the session: what the user asked, which skills ran, which tool calls were made. Sum up the repeatable process in two or three sentences and break it into distinct steps that make it reproducible.
        \\
        \\2. INTERVIEW: Ask the user with the AskUserQuestion tool, ONE question at a time, about:
        \\   - a name for the skill (short, lowercase, words joined by hyphens) and a one-line description
        \\   - when-to-use: the situation that should set this skill off
        \\   - the steps the skill performs, in order
        \\   - inline or fork: run inside this conversation, or as a separate forked sub-agent?
        \\   - where to save it: for this user everywhere (~/.zcode/skills) or for this workspace (.zcode/skills)
        \\   - how each step can be checked, so the skill is verifiable
        \\   Suggest an answer to each question and let the user accept or change it.
        \\
        \\3. ASSEMBLE: Put together a valid SKILL.md. Its frontmatter is a block between `---` lines holding name, description, when-to-use, allowed-tools (just the tools the steps need), context (inline or fork) and paths (only when the skill should switch on for certain files). Every frontmatter value stays on one line. The body is the numbered list of steps with their checks.
        \\
        \\4. WRITE: Create the file with the Write tool at <chosen-location>/<name>/SKILL.md, making any missing directories.
        \\
        \\5. CONFIRM: Give the user the path, then check that the new skill can be found (it shows up in /skills the next time skills are listed).
        ,
    },
    .{
        // bundled-skills-04: distinct from the `/security-review` REPL command
        // in repl_commands.zig (which this skill now backs, see skills.zig
        // renderRun) -- registering it here makes it Skill-tool-discoverable
        // and gives it a real allowed-tools restriction the REPL command never
        // had (no Write/Edit: this is a read-only review).
        // Provenance: this skill's name and listing text came from Claude
        // Code's bundled skill of the same name (the description, menu label
        // and when-to-use were ported, some verbatim; the body followed the
        // reference's steps). On 2026-12-24 the description, menu label,
        // when-to-use and body were replaced with original zcode text written
        // from a functional description; see PROVENANCE.md. The name,
        // aliases, argument hint, allowed tools and gates are unchanged.
        .name = "security-review",
        .description = "Run a security review of the changes waiting on the current branch",
        .when_to_use = "the branch's changes need a careful, high-confidence security pass before merge",
        .allowed_tools = &.{ "Bash", "Read", "Glob", "Grep", "LS", "Task" },
        .prompt_template =
        \\Check the changes on the current branch for security problems, diffing the branch against its merge base (origin HEAD). Only issues this branch introduces count; say nothing about the security of code it leaves alone. Work in phases so false positives are weeded out before the user sees them:
        \\
        \\PHASE 1 (survey): Start one sub-task with the Agent/Task tool that reads the branch's diff and lists every vulnerability that looks possible. Each entry needs a file:line, one sentence on the problem, and a confidence score from 0 to 10.
        \\
        \\PHASE 2 (filter): Give each Phase 1 entry a sub-task of its own; these may run in parallel. Each one looks at its single finding in isolation and either backs it with an exploit scenario of its own or throws it out as a false positive, again with a confidence score from 0 to 10.
        \\
        \\PHASE 3 (report): Keep only the findings that scored 8 or more in Phase 2. List them by severity, each with its file:line, a sentence describing it, a sentence on how it could be exploited, and a sentence on the fix.
        \\
        \\HARD EXCLUSIONS: none of these is ever a finding.
        \\  - Denial of service or resource exhaustion from unbounded loops or big inputs
        \\  - Secrets or credentials already sitting elsewhere in the repo that this diff did not add
        \\  - Absence of rate limiting
        \\  - Memory or CPU exhaustion caused by hostile input sizes
        \\  - Changes that only touch documentation, comments or test fixtures
        \\  - Theoretical issues with no concrete way to exploit them in this repo
        \\  - Missing validation of values the surrounding code already treats as trusted or internal
        \\  - Style, lint or code-quality points that carry no security risk
        \\  - Missing tests (a separate matter from a security finding)
        \\  - Vulnerabilities in third-party dependencies that this diff did not bring in
        \\  - Verbose logging that does not itself leak secrets or PII
        \\
        \\If nothing qualifies, say so plainly and name any category you could not check fully.
        ,
    },
    .{
        // Provenance: this skill's name and listing text came from Claude
        // Code's bundled skill of the same name (the description, menu label
        // and when-to-use were ported, some verbatim; the body followed the
        // reference's steps). On 2026-12-24 the description, menu label,
        // when-to-use and body were replaced with original zcode text written
        // from a functional description; see PROVENANCE.md. The name,
        // aliases, argument hint, allowed tools and gates are unchanged.
        .name = "update-config",
        .menu_description = "Settings changes: hooks, permissions, env vars",
        .description = "Changes zcode's settings.json. Use it when the user wants something to happen automatically (\"from now on, whenever X\", \"each time X happens\", \"always do Y after X\"): only a hook can do that, since the harness runs hooks and memory or preferences cannot. Also for allowing or denying tools (\"allow X\", \"add a permission\", \"move this permission\"), setting environment variables (\"set X=Y\"), troubleshooting hooks, and any other edit to settings.json or settings.local.json.",
        .when_to_use = "the user wants an automatic or recurring behaviour, a permission rule changed, an environment variable set, or a hook fixed: anything that belongs in settings.json and not in a prompt",
        .prompt_template =
        \\Make the change the user asked for in zcode's settings.json or settings.local.json:
        \\
        \\1. PICK THE FILE. User scope is ~/.zcode/settings.json (or ~/.claude/settings.json, which zcode also reads). Project scope is .zcode/settings.json or .claude/settings.json. Local, untracked overrides go in settings.local.json. Settings the whole team should get belong in project scope; settings for one machine belong in local scope.
        \\2. READ the file first, if it exists, so your edit merges with what is there instead of replacing it.
        \\3. EDIT the right part:
        \\   - "whenever X, do Y" and other automatic behaviour: a `hooks` entry (an event such as PreToolUse, PostToolUse or Stop, a matcher and a command).
        \\   - "allow X" or "deny X": the `permissions.allow` or `permissions.deny` list.
        \\   - "set VAR=value": the `env` map.
        \\4. CHECK that the file is still valid JSON before you write it.
        \\5. REPORT what changed and in which file. If the harness does not reload that file by itself, say the change needs a new session (or /reload-skills, or a restart).
        ,
    },
    .{
        // Provenance: this skill's name and listing text came from Claude
        // Code's bundled skill of the same name (the description, menu label
        // and when-to-use were ported, some verbatim; the body followed the
        // reference's steps). On 2026-12-24 the description, menu label,
        // when-to-use and body were replaced with original zcode text written
        // from a functional description; see PROVENANCE.md. The name,
        // aliases, argument hint, allowed tools and gates are unchanged.
        .name = "keybindings-help",
        .description = "Rebind keys, add chord shortcuts, or otherwise change keyboard shortcuts",
        .when_to_use = "the user wants another key for an action, a chord shortcut, a new submit key, or other changes to ~/.zcode/keybindings.json. For example: \"put this on ctrl+s\", \"make a chord for this\", \"use another submit key\", \"change my shortcuts\".",
        .allowed_tools = &.{ "Read", "Write", "Edit" },
        .prompt_template =
        \\Help the user change their keybindings:
        \\
        \\1. READ ~/.zcode/keybindings.json. If it does not exist, create it with no bindings.
        \\2. Pin down the action, the key combination, and whether it is a chord (such as `ctrl+x h`) or a single shortcut.
        \\3. Make sure the key is not one zcode reserves or the terminal takes for itself. The full reserved list is in src/cli/keybindings.zig; ctrl+c, ctrl+z and ctrl+d are the usual terminal ones. On a clash, tell the user and offer another key.
        \\4. WRITE the new binding into keybindings.json and keep every existing binding.
        \\5. CONFIRM the binding and say it applies from the next REPL start.
        ,
    },
    .{
        // Provenance: this skill's name and listing text came from Claude
        // Code's bundled skill of the same name (the description, menu label
        // and when-to-use were ported, some verbatim; the body followed the
        // reference's steps). On 2026-12-24 the description, menu label,
        // when-to-use and body were replaced with original zcode text written
        // from a functional description; see PROVENANCE.md. The name,
        // aliases, argument hint, allowed tools and gates are unchanged.
        .name = "fewer-permission-prompts",
        .description = "Find the read-only Bash and MCP calls you approve most in your transcripts and add them, ranked, to the project .claude/settings.json allowlist to cut prompts.",
        .menu_description = "Allow safe read-only commands you use often",
        .when_to_use = "the user keeps approving the same harmless read-only commands and wants zcode to stop asking",
        .allowed_tools = &.{ "Read", "Grep", "Glob", "Write", "Edit" },
        .prompt_template =
        \\Cut down permission prompts by allowlisting the read-only commands that actually get used here:
        \\
        \\1. SCAN recent session transcripts and tool-call logs for Bash and MCP calls that repeat and only read: git status/diff/log, ls, cat, grep, find, package-manager list or info commands, MCP resource fetches that only read. Never include anything that writes, deletes or calls a paid API.
        \\2. RANK them by how often they occur and keep the ones seen more than once or twice.
        \\3. READ the project's .claude/settings.json (or .zcode/settings.json) to see the current permissions.allow list.
        \\4. MERGE the new read-only patterns into permissions.allow without duplicating or dropping existing entries.
        \\5. CONFIRM what you added and remind the user they can trim the list in settings.json later.
        ,
    },
    .{
        // Provenance: this skill's name and listing text came from Claude
        // Code's bundled skill of the same name (the description, menu label
        // and when-to-use were ported, some verbatim; the body followed the
        // reference's steps). On 2026-12-24 the description, menu label,
        // when-to-use and body were replaced with original zcode text written
        // from a functional description; see PROVENANCE.md. The name,
        // aliases, argument hint, allowed tools and gates are unchanged.
        .name = "loop",
        .enabled = loopEnabled,
        .description = "Repeat a prompt or slash command at a set interval",
        .argument_hint = "[interval] <prompt or /command>",
        .when_to_use = "the user wants something repeated, a status polled again and again, or one run after a delay (\"look at the build every 10 minutes\", \"nudge me about X in two hours\"); not for a task that runs once now",
        .prompt_template =
        \\Use zcode's `/loop` command to repeat a prompt, or to run it once after a delay: `/loop [interval] <prompt or /command>`.
        \\
        \\- The interval is a number followed by s, m, h or d (`5m`, `2h`). Leave it out and the prompt fires once, right away, with no repeat.
        \\- `/loop` schedules the prompt with CronCreate and also fires it once immediately, so the user sees it work without waiting for the first tick.
        \\- CronList shows the user's current loops and schedules; CronDelete cancels one.
        \\- For one delayed run rather than a repeating loop, schedule a single cron entry (or use ScheduleWakeup, if it is available) instead of an interval.
        \\
        \\If the interval or the prompt is unclear, agree on it with the user before you create the loop.
        ,
    },
    .{
        // Provenance: this skill's name and listing text came from Claude
        // Code's bundled skill of the same name (the description, menu label
        // and when-to-use were ported, some verbatim; the body followed the
        // reference's steps). On 2026-12-24 the description, menu label,
        // when-to-use and body were replaced with original zcode text written
        // from a functional description; see PROVENANCE.md. The name,
        // aliases, argument hint, allowed tools and gates are unchanged.
        .name = "schedule",
        .description = "Create, change, list or run agents that run on a cron schedule",
        .aliases = &.{"routines"},
        .when_to_use = "the user wants background work on a schedule, a cron job set up, or their existing scheduled jobs managed; also a single run at a set time (\"do this once at 3pm\")",
        .prompt_template =
        \\Handle the user's scheduled work with zcode's cron tools:
        \\
        \\- CronCreate makes a new job, repeating on a cron expression or running once, with the prompt or command it should run.
        \\- CronList shows the jobs that exist.
        \\- CronDelete removes a job the user no longer wants. They may name it by id or by what it does; run CronList first when you are unsure which one they mean.
        \\
        \\Before creating anything, agree on the exact schedule (a cron expression, or a plain-language interval turned into one) and the prompt or command. For a single run at a given time, create a job that fires once rather than a repeating expression.
        ,
    },
    .{
        // Provenance: this skill's name and listing text came from Claude
        // Code's bundled skill of the same name (the description, menu label
        // and when-to-use were ported, some verbatim; the body followed the
        // reference's steps). On 2026-12-24 the description, menu label,
        // when-to-use and body were replaced with original zcode text written
        // from a functional description; see PROVENANCE.md. The name,
        // aliases, argument hint, allowed tools and gates are unchanged.
        .name = "claude-api",
        .menu_description = "Help with apps built on the Claude API",
        .description = "Help with apps built on the Claude API",
        .when_to_use = "the user is writing or debugging code that calls the Claude API or an Anthropic SDK, or asks an LLM question (which model, pricing, limits, caching, streaming, tool use, MCP) without saying which provider. Not when the task already uses another provider such as OpenAI/GPT, Gemini, Llama, Mistral, Cohere or Ollama.",
        .allowed_tools = &.{"WebFetch(domain:platform.claude.com)"},
        .prompt_template =
        \\Help the user build or fix an application that calls the Claude API. Facts that change over time (model ids, pricing, context windows, rate limits) come from platform.claude.com through WebFetch, never from memory. Cover whichever of these the question needs:
        \\
        \\1. Which model to use: the current model ids and how each trades off speed, cost and quality for this task.
        \\2. How requests look: the messages format, system prompts, and streamed versus complete responses.
        \\3. Tool use: defining tools and handling tool results over several turns.
        \\4. MCP: connecting Model Context Protocol servers instead of writing tool definitions by hand.
        \\5. Prompt caching and token counting, when the user is working on cost or speed.
        \\
        \\If the task already uses another LLM provider (OpenAI, Gemini, Llama, Mistral, Cohere, Ollama), point to that provider's documentation rather than assuming Claude.
        ,
    },
    .{
        // Provenance: this skill's name and listing text came from Claude
        // Code's bundled skill of the same name (the description, menu label
        // and when-to-use were ported, some verbatim; the body followed the
        // reference's steps). On 2026-12-24 the description, menu label,
        // when-to-use and body were replaced with original zcode text written
        // from a functional description; see PROVENANCE.md. The name,
        // aliases, argument hint, allowed tools and gates are unchanged.
        .name = "run",
        .menu_description = "Start this project's app and watch your change work",
        .description = "Start this project's app and use it to show a change working",
        .when_to_use = "asked to run, start or screenshot the app, or to show a change working in the running app and not only in its tests",
        .prompt_template =
        \\Start the project's real app and exercise it so the change can be seen working, instead of stopping once the tests pass:
        \\
        \\1. FIRST look for a project "run" skill (one written by run-skill-generator, for instance) that already explains how to build, start and check this app. If there is one, follow it.
        \\2. Without one, go by what kind of project this is: `zig build run`, `npm start`, `python -m <pkg>`, `cargo run`, the server's documented dev command, a TUI or Electron shell, or a browser flow.
        \\3. START it and go straight to the change: open the screen it affects, call the endpoint, run the CLI path.
        \\4. LOOK at what really happens (output, a screenshot, logs, the response body), not just at whether the process started.
        \\5. REPORT what you saw, and stop anything long-running you started.
        ,
    },
    .{
        // Provenance: this skill's name and listing text came from Claude
        // Code's bundled skill of the same name (the description, menu label
        // and when-to-use were ported, some verbatim; the body followed the
        // reference's steps). On 2026-12-24 the description, menu label,
        // when-to-use and body were replaced with original zcode text written
        // from a functional description; see PROVENANCE.md. The name,
        // aliases, argument hint, allowed tools and gates are unchanged.
        .name = "explain-usage",
        .description = "See in plain words what used up this session's tokens",
        .when_to_use = "the user asks why the session costs so much, wants token use broken down, or asks where the context budget went",
        .allowed_tools = &.{ "Read", "Grep" },
        .prompt_template =
        \\Explain in plain language what this session spent its tokens on:
        \\
        \\1. Read zcode's own cost and usage accounting for the session: the running total it keeps and the breakdown /cost shows.
        \\2. Find the biggest consumers: large tool output (file reads, command output), the system prompt with its dynamic sections, a long conversation history, the same large file read again and again.
        \\3. Write a few plain sentences, largest consumer first, instead of a bare table of figures.
        \\4. Where something looks wasteful (one big file read many times, say), suggest a concrete fix such as reading it once or narrowing it with Grep.
        ,
    },
    .{
        // Provenance: this skill's name and listing text came from Claude
        // Code's bundled skill of the same name (the description, menu label
        // and when-to-use were ported, some verbatim; the body followed the
        // reference's steps). On 2026-12-24 the description, menu label,
        // when-to-use and body were replaced with original zcode text written
        // from a functional description; see PROVENANCE.md. The name,
        // aliases, argument hint, allowed tools and gates are unchanged.
        .name = "batch",
        .description = "Plan a big change, then let background agents each open a PR",
        .when_to_use = "a broad mechanical change (migration, refactor, mass rename) spans many files and splits into independent pieces that can run in parallel",
        .prompt_template =
        \\Carry out a large change that splits into parallel pieces, in two phases:
        \\
        \\## Phase 1: Research and plan (plan mode)
        \\Study the codebase and find every independent piece the change breaks into (one per package, file group or migration target, for example). Write a plan that names each piece and what it needs. Call ExitPlanMode so the user can approve the plan before anything is started.
        \\
        \\## Phase 2: Start the workers (once the plan is approved)
        \\Start one background agent per piece with the Agent tool. Give each one only its piece, clear instructions and acceptance criteria. Each worker opens its own PR for its piece (`gh pr create`), never one shared PR, so the pieces can be reviewed and merged separately. Keep track of every worker and tell the user how each one ended.
        ,
    },
    .{
        // Provenance: this skill's name and listing text came from Claude
        // Code's bundled skill of the same name (the description, menu label
        // and when-to-use were ported, some verbatim; the body followed the
        // reference's steps). On 2026-12-24 the description, menu label,
        // when-to-use and body were replaced with original zcode text written
        // from a functional description; see PROVENANCE.md. The name,
        // aliases, argument hint, allowed tools and gates are unchanged.
        .name = "run-skill-generator",
        .menu_description = "Write a skill that knows how to run this project's app",
        .description = "Write or improve the run-<unit> skill: a project skill that tells agents how to build, start and drive this project's app",
        .when_to_use = "the user asks to set up the project, get it running, document how to run it, or check the build and run steps from a clean environment",
        .disable_model_invocation = true,
        .prompt_template =
        \\Write, or improve, a project skill named "run-<unit>" that records exactly how to build this project's app, start it, and confirm it is running:
        \\
        \\1. FIND OUT how the project is built and run today: build files, package manifests, dev scripts, the README's run instructions, CI config.
        \\2. PROVE the steps work from a clean checkout: build, start, then confirm it is really running with something concrete (a health check, a smoke test, a log line you expect).
        \\3. WRITE .zcode/skills/run-<unit>/SKILL.md, naming the unit after the app or service (run-server, run-cli). Give it frontmatter with name, description and when-to-use, and a numbered body: the build command, the start command, the check, and how to stop it.
        \\4. If a run-<unit> skill is already there, read it first and improve it rather than overwriting good content.
        \\5. TELL the user the file path, so the bundled "run" skill can find it next time.
        ,
    },
};

/// bundled-skills-03: short menu label for a bundled skill, falling back to its
/// full `description` when no `menu_description` was set.
pub fn menuDescriptionOf(skill: BundledSkill) []const u8 {
    return if (skill.menu_description.len > 0) skill.menu_description else skill.description;
}

/// bundled-skills-05: the `code-review` skill's parsed argument shape. A
/// leading `--fix` and/or `--comment` token (in either order) are recognized as
/// flags; whatever remains (trimmed) is the review target (a PR number,
/// branch name, or path). Allocation-free -- `target` aliases into `args`.
pub const CodeReviewArgs = struct {
    fix: bool = false,
    comment: bool = false,
    target: []const u8 = "",
};

/// Parse `code-review`'s argument string into structured flags/target instead
/// of leaving `--fix`/`--comment`/the trailing target as opaque freeform text
/// for the model to interpret itself (skills.zig's renderRun special-cases
/// this skill's name to use the result instead of the generic builtin-args
/// path).
pub fn parseCodeReviewArgs(args: []const u8) CodeReviewArgs {
    var out = CodeReviewArgs{};
    var rest = std.mem.trim(u8, args, " \t\r\n");
    while (true) {
        if (std.mem.startsWith(u8, rest, "--fix")) {
            out.fix = true;
            rest = std.mem.trim(u8, rest["--fix".len..], " \t\r\n");
            continue;
        }
        if (std.mem.startsWith(u8, rest, "--comment")) {
            out.comment = true;
            rest = std.mem.trim(u8, rest["--comment".len..], " \t\r\n");
            continue;
        }
        break;
    }
    out.target = rest;
    return out;
}

/// Find a bundled skill by name (case-insensitive).
pub fn findByName(name: []const u8) ?BundledSkill {
    for (skills) |skill| {
        if (std.ascii.eqlIgnoreCase(skill.name, name)) return skill;
    }
    return null;
}

const testing = std.testing;

test "findByName finds simplify" {
    const skill = findByName("simplify");
    try testing.expect(skill != null);
    try testing.expectEqualStrings("simplify", skill.?.name);
}

test "findByName case insensitive" {
    try testing.expect(findByName("DEBUG") != null);
    try testing.expect(findByName("nonexistent") == null);
}

test "skillify is gated: present in the array, default-disabled, others always on" {
    // The skillify skill ships in the array but its gate is the env-driven
    // opt-in, while every other bundled skill is always enabled.
    var found_skillify = false;
    for (skills) |skill| {
        if (std.mem.eql(u8, skill.name, "skillify")) {
            found_skillify = true;
            // skillifyEnabled mirrors the live gate: false unless the opt-in
            // env var is truthy. The test process does not set it.
            try testing.expect(skill.enabled == skillifyEnabled);
        } else {
            // Every non-authoring bundled skill is unconditionally enabled.
            try testing.expect(skill.enabled());
        }
    }
    try testing.expect(found_skillify);
}

test "bundled-skills-19: debug is session/log diagnosis, read-only; fix-bug carries the old code-fixing content" {
    const dbg = findByName("debug").?;
    try testing.expect(std.mem.indexOf(u8, dbg.description, "debug logs") != null);
    // Read-only diagnosis of the session itself, not of the user's code.
    try testing.expect(std.mem.indexOf(u8, dbg.prompt_template, "not in the user's application code") != null);
    try testing.expect(std.mem.indexOf(u8, dbg.prompt_template, "This skill only reads") != null);
    try testing.expectEqual(@as(usize, 3), dbg.allowed_tools.len);
    try testing.expect(std.mem.eql(u8, dbg.allowed_tools[0], "Read"));
    try testing.expect(std.mem.eql(u8, dbg.allowed_tools[1], "Grep"));
    try testing.expect(std.mem.eql(u8, dbg.allowed_tools[2], "Glob"));
    try testing.expect(std.mem.indexOf(u8, dbg.prompt_template, "Track down the cause of this failure") == null);

    const fix = findByName("fix-bug").?;
    try testing.expect(std.mem.indexOf(u8, fix.prompt_template, "Track down the cause of this failure") != null);
}

test "bundled-skills-05: code-review replaces review; parseCodeReviewArgs recognizes --fix/--comment and a target" {
    const cr = findByName("code-review").?;
    try testing.expect(std.mem.eql(u8, cr.aliases[0], "review"));
    try testing.expect(findByName("review") == null); // bundled_skills.findByName checks canonical name only; skills.zig resolves the alias

    const parsed = parseCodeReviewArgs("--fix main");
    try testing.expect(parsed.fix);
    try testing.expect(!parsed.comment);
    try testing.expectEqualStrings("main", parsed.target);

    const both = parseCodeReviewArgs("--comment --fix 123");
    try testing.expect(both.fix);
    try testing.expect(both.comment);
    try testing.expectEqualStrings("123", both.target);

    const bare = parseCodeReviewArgs("feature-branch");
    try testing.expect(!bare.fix and !bare.comment);
    try testing.expectEqualStrings("feature-branch", bare.target);

    const none = parseCodeReviewArgs("");
    try testing.expect(!none.fix and !none.comment);
    try testing.expectEqualStrings("", none.target);
}

test "bundled-skills-04: security-review excludes Write/Edit and covers the phased methodology" {
    const sr = findByName("security-review").?;
    for (sr.allowed_tools) |t| {
        try testing.expect(!std.mem.eql(u8, t, "Write"));
        try testing.expect(!std.mem.eql(u8, t, "Edit"));
    }
    try testing.expect(std.mem.indexOf(u8, sr.prompt_template, "confidence") != null);
    try testing.expect(std.mem.indexOf(u8, sr.prompt_template, "HARD EXCLUSIONS") != null);
    try testing.expect(std.mem.indexOf(u8, sr.prompt_template, "PHASE 1") != null);
    try testing.expect(std.mem.indexOf(u8, sr.prompt_template, "PHASE 2") != null);
}

test "bundled-skills-07/09/14: update-config, fewer-permission-prompts and explain-usage descriptions route the right requests" {
    // These descriptions were once the reference's verbatim and were replaced
    // with original text on 2026-12-24 (see PROVENANCE.md). What they must
    // still tell the model is pinned here, not their wording.
    const uc = findByName("update-config").?.description;
    // Automation needs a hook, because the harness runs hooks and memory cannot.
    try testing.expect(std.mem.indexOf(u8, uc, "settings.json") != null);
    try testing.expect(std.mem.indexOf(u8, uc, "only a hook") != null);
    try testing.expect(std.mem.indexOf(u8, uc, "memory or preferences cannot") != null);
    // Permissions, env vars, hook troubleshooting and the local file.
    try testing.expect(std.mem.indexOf(u8, uc, "allowing or denying tools") != null);
    try testing.expect(std.mem.indexOf(u8, uc, "environment variables") != null);
    try testing.expect(std.mem.indexOf(u8, uc, "troubleshooting hooks") != null);
    try testing.expect(std.mem.indexOf(u8, uc, "settings.local.json") != null);

    const fpp = findByName("fewer-permission-prompts").?.description;
    try testing.expect(std.mem.indexOf(u8, fpp, "read-only Bash and MCP") != null);
    try testing.expect(std.mem.indexOf(u8, fpp, ".claude/settings.json") != null);
    try testing.expect(std.mem.indexOf(u8, fpp, "allowlist") != null);

    const eu = findByName("explain-usage").?.description;
    try testing.expect(std.mem.indexOf(u8, eu, "tokens") != null);
    try testing.expect(std.mem.indexOf(u8, eu, "plain words") != null);
}

test "bundled-skills-08/10/11/12/13/15: the rest of the new bundled skills resolve" {
    try testing.expect(findByName("keybindings-help") != null);
    try testing.expect(findByName("loop") != null);
    try testing.expect(findByName("run") != null);

    const sched = findByName("schedule").?;
    try testing.expect(std.mem.indexOf(u8, sched.prompt_template, "CronCreate") != null);
    try testing.expect(std.mem.indexOf(u8, sched.prompt_template, "CronList") != null);
    try testing.expect(std.mem.indexOf(u8, sched.prompt_template, "CronDelete") != null);

    const api = findByName("claude-api").?;
    var found_webfetch = false;
    for (api.allowed_tools) |t| {
        if (std.mem.startsWith(u8, t, "WebFetch")) found_webfetch = true;
    }
    try testing.expect(found_webfetch);

    const batch = findByName("batch").?;
    try testing.expect(std.mem.indexOf(u8, batch.prompt_template, "Phase 1") != null);
    try testing.expect(std.mem.indexOf(u8, batch.prompt_template, "Phase 2") != null);
}

test "bundled-skills-missed-228: run-skill-generator is menu-only (disable_model_invocation, still user-invocable)" {
    const gen = findByName("run-skill-generator").?;
    try testing.expect(gen.disable_model_invocation);
    try testing.expect(gen.user_invocable);
}

test "bundled-skills-missed-226: menuDescriptionOf falls back to description when unset" {
    // security-review sets no explicit menu_description.
    const sr = findByName("security-review").?;
    try testing.expectEqualStrings(sr.description, menuDescriptionOf(sr));
    // run has an explicit, shorter menu_description.
    const run_skill = findByName("run").?;
    try testing.expect(!std.mem.eql(u8, run_skill.menu_description, run_skill.description));
    try testing.expectEqualStrings(run_skill.menu_description, menuDescriptionOf(run_skill));
}
