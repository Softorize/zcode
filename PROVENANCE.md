# Source provenance

`zcode` is published under Apache-2.0. For that licence to be reliable,
maintainers must be able to establish that every distributed source and
documentation file is either original work, used under a compatible license, or
reimplemented solely from permitted public behavior and documentation.

## Current review status

**Not cleared.** The repository has been public since 2026-08-20, and the
review described below has not been completed. This file originally made that
review a condition of publication.

The tree contains many comments and internal audit records describing code,
prompts, word lists, schemas, and behavior as "ported" or "verbatim" from
Claude Code. Historical planning material also records use of a leaked
source-map artifact. Those statements are provenance evidence; removing the
wording does not establish independent authorship.

On 2026-12-24 a first remediation pass replaced much of the ported prose with
new text. It is described in the next section. It reduces the amount of copied
expressive text in the current tree; it does not clear anything.

Anyone evaluating zcode for redistribution or commercial use should treat the
review clusters listed at the end of this file as unresolved.

## 2026-12-24: ported prose replaced with new text

### What was replaced

Expressive text that zcode's own comments recorded as ported, copied or
mirrored from Claude Code was replaced. In a few places text with no such
comment was replaced too, because its structure plainly followed the reference;
the comment at each of those passages says so. A second pass the same day
checked the unmarked passages the first pass had left; see "Unmarked text
checked in the second pass" below.

- **Static system prompt** (`src/core/system_prompt.zig`): the intro, every
  section heading and body, and the ported bullets of the tools section.
- **Dynamic prompt text** (`src/core/prompt_engine.zig`,
  `src/core/prompt_helpers.zig`): the security advisory, the session tips, the
  continuation directive after compaction, the headless autonomy paragraph, the
  end-of-turn and state-change checks, the language section, and the line shown
  for an empty memory index.
- **Memory**: the whole auto-memory block (`memory_prompt.zig`, including the
  sentences the headless variant had copied), the memory-selector prompt
  (`memory_relevance.zig`), the save acknowledgements (`memory_messages.zig`),
  the stale-memory caveat (`memory.zig`), and the extraction, session-notes and
  consolidation prompts (`extract_memories.zig`, `session_memory.zig`,
  `dream.zig`).
- **Side-model prompts**: the main and partial compaction prompts
  (`compaction.zig`), the coordinator persona and context block
  (`coordinator_mode.zig`), the handoff-classifier notices, the prompt and agent
  hook prompts (`hook_exec_prompt.zig`), the side-question, session-title and
  session-search prompts, and the tool-use summary prompt.
- **Tool text**: the Bash, Read, Write, Edit, Grep and Glob descriptions
  (`src/tools/tool_descriptions.zig`); the tool and parameter descriptions in
  `src/tools/tool_schemas.zig` for TaskCreate, TodoWrite, ExitPlanMode,
  AskUserQuestion, Skill, Agent, Sleep, LSP, CronCreate, ToolSearch,
  StructuredOutput, ScheduleWakeup (first sentence), ReadMcpResourceDirTool and
  Glob's parameters; the StructuredOutput prompt; Glob's truncation hint. The
  first rewrite of Read, Edit, Write and Grep kept the old bullet order; the
  second pass regrouped them so that order is gone.
- **Built-in agents, skills and styles**: the general-purpose, statusline-setup
  and zcode-guide agent text (`agents.zig`); the description, menu label,
  when-to-use text and body of the 15 bundled skills named after Claude Code's
  (`bundled_skills.zig`); the legacy security-review prompt (`review_flow.zig`);
  the Explanatory and Learning output styles (`output_styles.zig`).
- **Commands and notices**: the `/init`, `/commit`, `/pr` and `/explain-usage`
  prompts, the `/recap` fallbacks and the `/loop` usage text
  (`repl_commands.zig`); the rejection, denial and plan-rejection messages
  (`messages.zig`); the worktree notice (`agent_isolation.zig`); the
  memory-fork refusal messages (`agent_tools.zig`); the `/context` suggestion
  texts (`context_suggestions.zig`).
- **User-facing copy**: the trust-gate intro and closing, the
  bypass-permissions warning, the auto-mode and bypass dialog bodies, the
  `/help` intro, the plugin trust warning, the permission-rule validation
  messages, and the `/exit` farewell lines.
- **Word lists**: the spinner verbs, the turn-completion verbs, the slug
  adjectives, verbs and nouns (`word_slug.zig`), the example-prompt templates,
  and the double-Esc tip. The new lists are new selections, not reorderings.

### Unmarked text checked in the second pass

These passages had no port marker. Their origin cannot be settled from the
repository: the public history starts with a squashed import on 2026-08-20, so
there is no record of who wrote them or what they were written from. They were
not compared against Claude Code, because that would mean consulting it. The
check was therefore a judgement on the text itself, and each passage was
handled as follows.

- **Replaced as a precaution**, with original text written from a functional
  description:
  - the EndConversation, PushNotification, SendUserFile, ReportFindings,
    SendUserMessage, ListAgents and Monitor descriptions in
    `src/tools/tool_schemas.zig`, written during the Claude Code tool-parity
    work;
  - the Explore, Plan, verify and reviewer agent descriptions and prompts in
    `src/core/agents.zig`, and the matching agent list in the orchestration
    reminder in `src/core/prompt_engine.zig`;
  - the fix-bug, commit, test and plan skills in `src/core/bundled_skills.zig`;
  - the KAIROS self-check prompt in `src/kairos.zig` (KAIROS is also a Claude
    Code feature name; the name is kept);
  - the two truncation-recovery nudges in `src/agent_runtime.zig`;
  - the git-status block at the start of the model's context in
    `src/core/context.zig`;
  - the help text of 22 compatibility flags in `src/cli/args.zig`, which were
    full descriptions that may have followed the reference CLI's help
    (`--add-dir`, `--tools`, `--mcp-config`, `--strict-mcp-config`,
    `--plugin-dir`, `--settings`, `--setting-sources`, `--debug`,
    `--debug-file`, `--brief`, `--forward-subagent-text`,
    `--prompt-suggestions` and ten more, listed in the comment above
    `printUsage`). `docs/reference/cli.md` carries the same new lines.
    `docs/man/zcode.1` is generated from the same text.
- **Left as they are**:
  - the one-line slash-command descriptions in `src/cli/repl_help.zig`. They
    are short labels written in zcode's own terms (ZCODE.md, fullscreen, leader
    keys). Without consulting the reference, none could be identified as a
    full sentence taken from it;
  - the remaining flag help lines in `src/cli/args.zig`: short labels, value
    lists and zcode-only flags.

Each passage replaced in the first pass carries a comment saying it was
originally ported, from where when the old comment said, and that it was
replaced on 2026-12-24. Each passage replaced in the second pass carries a
comment saying it had no port marker and was replaced as a precaution. Two
comments that quoted a replaced passage in full (the trust gate in
`src/cli/repl.zig` and the help intro in `src/cli/repl_help.zig`) now describe
it instead and point to Git history.

### How the new text was written

The new text was written on 2026-12-24 by an AI coding assistant: Anthropic's
Claude (model Claude Opus 5.5), running as several Claude Code agents in the
first pass and as one of them in the second. For each passage an agent first
wrote a plain functional description of what the passage must achieve (its
rules, facts and output constraints) and then wrote new wording from that
description, with a new structure where the passage allowed it. Those working
notes were not committed.

**This is not a clean-room rewrite.** The agents that wrote the descriptions
and the agents that wrote the new text were the same, and they could see the old
text while doing both. The behavioural rules were kept on purpose, so the new
passages still say the same things in the same places, and some structure and
short phrases follow from that. The agents were instructed not to open Claude
Code source, binaries, captured string dumps or reference checkouts, and to
work only from the old text in this tree. The only similarity checks run were
a search of the current tree for surviving six-word runs of the replaced text
and a word-overlap comparison of the rewritten constants and tool
descriptions with the text they replaced. No comparison against Claude Code itself was made,
and an AI model can reproduce phrasing it has seen elsewhere.

### What remains from the ported material

- **Behaviour and algorithms** ported from Claude Code throughout `src/`: the
  agent loop, compaction and memory mechanics, permission and denial handling,
  hooks, skills and agents, coordinator mode, and their comments.
- **Interoperability names and formats**: tool names, parameter and JSON field
  names, settings keys, environment variable names, tag names such as
  `<system-reminder>`, wire and SDK message formats, exit codes, and the
  `claude-code-hint` protocol.
- **Fact lists and constants**: the binary-extension and blocked-device lists
  (`src/tools/file.zig`), the safe and dangerous environment-variable lists
  (`managed_security.zig`), the denial limits (`denial_tracking.zig`), size and
  token limits, the memory type names, frontmatter fields and index format, and
  the line-number format (`format.zig`).
- **The rules the prompts carry** and the order of the system-prompt sections.
- **Short labels and one-line descriptions**, many of them taken from captured
  reference strings: status and spinner labels such as "esc to interrupt",
  dialog titles and choice labels, the one-line slash-command descriptions in
  `src/cli/repl_help.zig`, the CLI flag help lines in `src/cli/args.zig`, short
  tool-result labels, the output-style insight banner line, the one-line
  descriptions of the built-in output styles, and `TODO(human)`,
  and the `/statusline` default directive.
- **Strings kept because tests, benches or SDK clients match on them**: the MCP
  requires-user-interaction refusal (`agent_tools.zig`), the Skill-tool refusal
  strings (`agent_runtime.zig`, `src/tools/misc.zig`), the interrupt markers and
  synthetic tool-result placeholder (`messages.zig`), the `REDIRECT DETECTED:`
  marker, the `--print` gate errors in `src/sdk/output.zig`, and the
  retry-status line.
- **Unmarked short labels** in `src/cli/repl_help.zig` and `src/cli/args.zig`,
  checked as described above but not compared against the reference.
- **Records of the port**: comments across `src/` that cite or quote Claude Code
  sources, the `docs/parity-audit-2026-05-29/` corpus and other planning
  documents, `CHANGELOG.md` entries, and the captured reference fixtures under
  `scenarios/`. None of these were changed.
- **Git history**: every replaced passage is still in the history before this
  change.

This pass makes no claim of legal clearance. The process below still applies to
everything listed here, including the new text.

## Required clearance process

For each flagged implementation:

1. Identify the author and the material consulted.
2. Classify the source as public documentation, black-box observation,
   compatible open-source code, or non-public/reference source.
3. Record any applicable license and attribution requirement.
4. Replace code derived from non-public or incompatible material through an
   independently specified and implemented clean-room process.
5. Have a maintainer and qualified legal reviewer sign off on the resulting
   inventory.
6. Only then rewrite Git history if it contains material that cannot be
   distributed. Rotate any exposed credentials before the rewrite.

Because GitHub publishes reachable history, deleting or sanitizing a file in
the current tree is not sufficient. After clearance, either publish a new
squashed repository from the cleared tree or perform an explicitly approved
history rewrite and force-push. Do not reuse the current history by default.

## Known review clusters

- Model-facing prompts, tool descriptions, and schemas. Prose replaced on
  2026-12-24 (not clean-room); schemas, names and the rules remain.
- Security and permission constants and allowlists.
- Spinner, completion, slug, and example-command word lists. Replaced on
  2026-12-24 with new selections.
- Claude Code compatibility commands and configuration behavior.
- The `docs/parity-audit-2026-05-29/` corpus and related gap matrices.
- Captured reference fixtures under `scenarios/` and capture tooling.

This file records an open question. It is not a claim that the tree has been
cleared, and it is not legal advice.
