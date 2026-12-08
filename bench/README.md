# zcode parity benchmark

A black-box, deterministic, zero-cost harness for measuring how close zcode is
to the behaviour Claude Code's public documentation describes.

Both CLIs are driven against the same **scripted local mock** of the public
Anthropic Messages API. There is no real model, no network, no API spend and no
flakiness from model sampling: the mock decides exactly what the "assistant"
says, in what order, and when to fail. What the benchmark measures is the
**CLI's** behaviour — what it writes to disk, what it exits with, what it prints,
and the *structure* of the requests it sends.

```
bench/
  run.sh                  entry point (bash 3.2 compatible)
  runner.py               orchestration, sandboxing, scoring
  mockapi.py              the scripted Messages API stand-in
  asserts.py              the assertion vocabulary
  scenario.py             scenario loading, validation, placeholders
  adapters/zcode.py       maps a neutral scenario onto zcode
  adapters/reference.py   maps a neutral scenario onto the reference CLI
  scenarios/<cat>/<id>/   one directory per scenario
  reference_status.json   committed: which scenarios the reference passes
  baseline.json           committed: which scenarios zcode passes (the ratchet)
  results/                gitignored: per-run reports
```

Python 3 standard library only. No pip dependencies, ever.

### The other tiers

This benchmark answers "does zcode implement the documented protocol?" It
cannot answer "can zcode actually finish a piece of work?" — a CLI can be
protocol-perfect and still mangle a quote or give up after one failing command.

That question belongs to **`bench/live/`**: the same two CLIs, driven against a
*real* model through real coding tasks, each scored by a hidden check script
against the artifact left on disk. It needs an inference endpoint, it is not
deterministic, and it is **not in CI**. See `bench/live/README.md`.

Nor can it answer **"does zcode behave like a terminal application?"** — it
drives both CLIs headlessly, which is what "No interactive coverage" under
Known limitations below has always meant.

That question belongs to **`bench/tui/`**: the same two CLIs and the same
`mockapi.py`, the same throwaway `HOME`/config dir and `env -i` isolation
(it reuses `bench/adapters/` for both), but driven through a **real
pseudo-terminal** with a VT100 screen model, so the assertions run against the
text a user would see rather than against the bytes a repaint happened to emit.
It covers startup and SIGWINCH, multi-line input, Ctrl-C / Ctrl-D / Esc,
history recall, slash commands, interactive permission prompts and mode
switching, `@file` mentions, `!` shell mode, bracketed paste, `--continue`, a
40-column terminal, `NO_COLOR` with `TERM=dumb`, piped stdin against a TTY
stdout, and whether the terminal is handed back usable on exit. A second round
added the rest of the documented interactive surface: the readline editing keys
and the cursor, wrapped and wide/emoji input, Ctrl-L / Ctrl-O / Ctrl-B /
Ctrl-Z, vim editing mode, queued prompts, the rewind menu and checkpoint
restore, the locally answered commands (`/context`, `/config`, `/status`,
`/memory`, `/permissions`, `/agents`, `/resume`, `/mcp`, `/terminal-setup`),
the ones that ask the model (`/compact`, `/init`, `/review`), `/export`,
`/add-dir`, a custom slash command, a custom status line, a custom output
style, hooks and MCP inside a session, 200x60 and 20x10 terminals, and SIGTERM
and SIGHUP. Python 3 stdlib only (`pty`, `termios`, `select`, `struct`),
deterministic against the same scripted mock, with its own
`reference_status.json` and `baseline.json` ratchet and its own
**non-blocking** CI job. 90 scenarios after round 25 grew it from 66; the
reference passes all 90 and so does zcode as of round 26, which is 85 of 85
scored (five discriminate nothing and declare `scored: false`). See
`bench/tui/README.md` for the gaps and for
why a screen model, a behavioural readiness barrier and a process-group kill
are all load-bearing.

---

## How to run

```sh
bench/run.sh --list                       # what scenarios exist
bench/run.sh --cli zcode                  # the thing under test
bench/run.sh --cli reference              # calibrate the scenarios
bench/run.sh --cli both --jobs 6          # both, in parallel
bench/run.sh --cli zcode --category tools
bench/run.sh --cli zcode --id write-creates-file --keep
bench/run.sh --check-baseline             # the ratchet (CI runs this)
bench/run.sh --cli zcode --json /tmp/r.json
```

| flag | meaning |
| --- | --- |
| `--cli zcode\|reference\|both` | which CLI to drive (default `zcode`) |
| `--category C` | only scenarios in category `C` |
| `--id ID` | only scenario `ID` (repeatable) |
| `--jobs N` | run N scenarios concurrently (default 4) |
| `--json FILE` | also write the whole report to `FILE` |
| `--list` | print the scenario table and exit |
| `--keep` | keep each scenario's temp dir for debugging |
| `--verbose` | include stdout/stderr tails for passing runs too |
| `--check-baseline` | run zcode; exit non-zero if a `baseline.json` id now fails |
| `--write-baseline` | rewrite `baseline.json` from this zcode run |
| `--write-reference-status` | rewrite `reference_status.json` from a reference run |

Binary overrides: `BENCH_ZCODE_BIN` (default
`/Users/lilityervandyan/Projects/zcode/zig-out/bin/zcode`), `BENCH_REFERENCE_BIN`
(default: `claude` on `PATH`), `BENCH_PYTHON`.

Exit status: `0` when everything asked for passed, `1` on a failure or a
baseline regression, `2` on a malformed scenario or a bad invocation.

### Scoring

`bench/results/<cli>.json` holds per-scenario `pass`/`fail`/`error`, every failed
assertion with expected vs. actual, the duration, and the request counts. The
zcode report also carries:

**PARITY SCORE = zcode passes / scenarios the reference passes.** A scenario the
reference fails is excluded from the denominator, because such a scenario is
evidence that the *scenario* is wrong, not that zcode is.

**Current score: 819 / 819 = 100%** (zcode 0.12.110, reference `claude` 2.1.337,
all 819 ids calibrated in one pass). Round 26 closed all 11 ids its
completeness pass had left open, across six lanes, so the ratchet went from 807
to 819 — every scenario in the suite — with nothing removed. Its lanes were
mostly about a documented guarantee that no code read: `worktree.baseRef` and
`worktree.sparsePaths` were parsed into a struct nobody consulted, so every
worktree branched from the developer's local `HEAD` and checked out the whole
monorepo; the OS sandbox had no protected-path list at all, so
`allowWrite: ["<workdir>/**"]` left `.mcp.json` and `.git/hooks/pre-commit`
writable to a sandboxed command; a hook that declared no `timeout` inherited
its type's ten-minute default on the events the docs lower to ten or thirty
seconds, and a SIGTERM'd headless run exited from inside its own signal handler
so the `SessionEnd` hook never ran; the per-file limit on instruction files
that load on demand was a uniform byte knob of zcode's own invention rather
than the documented character limit derived from the context window; and the
protected-path floor was refusing every write the auto-memory feature is made
of. See the 0.12.109 section of `CHANGELOG.md`.

The round-25 miss,
`worktree-symlink-directories-links-the-named-directory-into-the-worktree`, was
the one measurement bug in zcode's own favour, and closing it is worth
recording: the worktree behaviour was already right and what failed was zcode's
own Bash tool-result preamble. The result opened with `$ <command>`, so a
command carrying `else echo NM-NOLINK` tripped the scenario's
`content_not_contains` on the echoed command text whatever the behaviour was.
More generally, **the command's own text inside what the model reads back as
that command's output means a command mentioning a string satisfies any claim
about its output containing that string, including from a branch that never
ran.** The preamble is gone from every result shape; the command still appears
in the `[suggested_action=/! <command>]` line, where it is an instruction
rather than an echo. The scenario was never edited and was not in
`baseline.json` until this round.

Round 26's own ubuntu-latest parity job surfaced one more scenario that had
been ratcheted on macOS evidence and had never passed on Linux, the same way
round 24's did:
`sandbox-denyread-from-the-settings-flag-outranks-a-repository-allowread`. The
two sandbox backends disagreed about a wildcard entry — Seatbelt translates a
pattern into an anchored regex in the deny direction, bwrap skipped every
pattern with a warning — so the documented lock held on macOS and not on
Linux. Fixed at the root (see the 0.12.110 entry in `CHANGELOG.md`), not
un-ratcheted. **A scenario whose subject is the sandbox's filesystem layer
needs reading on both backends before its id goes in `baseline.json`: the
macOS leg is where this suite mostly runs, and `bench/run.sh` cannot tell
"zcode enforces this" from "zcode enforces this on the OS you are on".**

Round 25 re-ran the **whole** suite on the reference rather than only the
scenarios a pass had just added, because the calibration had drifted into two
generations: the 24 ids the twenty-fifth completeness pass added were run on
`claude` 2.1.337 and the 766 before them were last run on 2.1.333. On 2.1.337
the answer is **790 / 790, with not one scenario changed** — no behaviour the
suite pins moved across 2.1.334, 2.1.335, 2.1.336 or 2.1.337, so there was
nothing to reclassify as a documented change, a fragile scenario or reference
flakiness. `reference_status.json` is now one generation again, and a changed
reference result stays what it is meant to be: evidence, not a calibration
artefact. The hooks/sessionend family passed at `--jobs 2` with no serial
re-run needed, so `2` is the load to re-run a whole suite at on macOS; `6` is
still not safe there, on either CLI.

Reading the public changelog for the four versions in between turned up one
documented, headlessly reachable behaviour zcode did not have: the
replayed-thinking probe (`core/thinking_probe.zig`), the one documented
exception to "an unrecognised 4xx is never replayed". Five scenarios came out
of that reading — the probe's two arms, the cache breakpoint the
`__SYSTEM_PROMPT_DYNAMIC_BOUNDARY__` line puts on the static half of a
`--system-prompt`, and the two launch-robustness arms of `--allowedTools "*"`
and a `--tools` list naming a tool this version does not have. zcode failed
one of the five (the probe's armed arm) and was passing a second one
vacuously, having no probe for the switch to turn off. The suite went
790 -> 795 and that lane's ratchet 781 -> 786. With all seven of round 25's
lanes merged the ratchet ends at **794**, six ids above the 788 the round
opened with (`CLAUDE_PID` and `traceparent` in a Bash command and in a hook
command, the Glob null-byte refusal, and `${VAR}` expansion in a managed MCP
allowlist entry) and nothing removed.

Review of that lane found the probe's direct-API gate asking the wrong
question, and the finding generalises past this feature: **a gate about "where
does this request go" has to be handed the endpoint the transport was built
with, not the environment variable that usually names it.** The gate read
`ANTHROPIC_BASE_URL`, but `providers/mod.makeProviderConfig` resolves an
explicit `AdapterOverrides.base_url` *ahead* of that variable, and
`agent_history.providerAdapterOverrides` fills it from the user-settable
`provider_base_url` / `local_base_url` / `fallback_provider_base_url` keys. So
the whole feature was inert for an operator whose gateway lives in
`settings.json` — and in the mirror case, where the variable named a gateway
and config named the direct API, the gate armed two extra whole-conversation
POSTs against `api.anthropic.com`, the one endpoint env-vars says they must
never reach. Neither direction was reachable from the suite, because this
adapter writes *both* routes at once (`bench/adapters/zcode.py` sets
`provider_base_url` **and** `ANTHROPIC_BASE_URL`, both at the mock), so the two
agree in every scenario and a scenario cannot separate them; the regressions
are unit tests at the seam. Two siblings of the same root came out with it:
`zcode doctor` ran its egress/SSRF/plaintext verdict against the variable
rather than the configured URL, so an allowlisted variable passed a run whose
real endpoint was cloud metadata; and `docs/reference/providers.md` documented
the precedence backwards. A third is recorded and left open — that check still
does not know `local_base_url`, which outranks both for `local` / `ollama`, and
folding it in changes the check's output for every local run (the key defaults
to `http://127.0.0.1:11434`), so it wants calibrating on its own rather than
riding along with a precedence fix.

The cache-breakpoint scenario is worth a note, because its first draft was
itself vacuous and the only thing that caught it was running the negative
control. "The text above that line gets its own cache breakpoint" looks like a
job for `request_cache_control`, but the reference spends exactly two
breakpoints in `system` **with the boundary line and two without it** — the
field-level count discriminates nothing, and a scenario asserting `min: 2`
would have passed on a CLI that ignored the line entirely. What does
discriminate is per block: the block holding the static marker carries a
breakpoint, and the per-run marker is in a different block. That is what the
new `request_marker_block` assertion asks, and the rule it came from is a
general one — **calibrate a new assertion against the arm that is supposed to
fail, not only the arm that is supposed to pass.**

One documented gap from that reading is left open for want of a fixture, not
for want of a finding: `CLAUDE_CODE_WEBFETCH_SILENCE_MS` (env-vars, v2.1.333
or later) caps how long `WebFetch` waits **with no data arriving**, and
`src/tools/http.zig` passes curl a `--max-time` total-transfer cap and no
silence cap at all, so zcode has no reader for the variable and no no-data
timeout under it. No scenario can reach it today: `mockapi.py` serves the
Messages API and answers every other path at once, so a scenario would need a
deliberately stalling HTTP fixture beside it — which is new mock
infrastructure, and the kind that both CLIs have to be calibrated against
before anything is implemented.

Round 24's own ubuntu-latest parity job surfaced one scenario that had been
ratcheted on macOS evidence and had never passed on Linux, because the
behaviour it pins was being decided by whether `/bin/sh` is bash or dash; that
is fixed at the root rather than un-ratcheted (see the `${user_config.*}` entry
in the 0.12.104 section of `CHANGELOG.md`).
Round 24 closed all 13 ids left open by the completeness pass before it (`b43ccdb`,
whose subject line repeats "twenty-second" but is the twenty-third) and
added 3 scenarios of its own, taking the suite 763 -> 766; the ratchet went from
750 to 766 with nothing removed. Its six lanes were mostly about judging a path
by what it resolves to rather than by the string that was asked for: a rule's
`paths:` globs were handed to the skill-visibility matcher, whose `*` crosses
`/`, so most of the documented pattern table did not hold; the auto-attached
file context did no symlink resolution at all despite a comment claiming it did,
so a link inside the workspace pointing outside it leaked its target into every
request of the run; and a Bash write destination outside the working directories
had no containment floor under it in any permission mode. Elsewhere: three Bash
classification answers were wrong before any rule spoke (`xargs`, a
`2>/dev/null` redirect, and the empty-workspace guard); a plugin manifest's
sub-objects were never validated and a refused one in an installed root took
every sibling plugin down with it; the stream-json `system/init` event published
no `capabilities` array and an `interrupt` was answered with an empty success
payload rather than the documented receipt; `--resume <id>` resumed an arbitrary
copy when two other projects held that id; and a `SessionEnd` hook the user had
just installed was killed inside the loader before its first line. See the
0.12.103 section of `CHANGELOG.md`. The interactive tier (`bench/tui/`) scores
**85 / 85 = 100%** of its scored scenarios separately, over 90 scenarios after
round 25 grew it from 66 (five are `scored: false`); zcode passes all 90 as of
round 26, which closed the two that were left — Tab accepting the showing
completion instead of starting the `tab tab` chord, and Up taking a queued
message back mid-turn. `bench/tui/README.md` records what each turned out to
be.

The round before it scored **739 / 739 = 100%** (zcode 0.12.102).
Round 23 closed all 13 ids left open by the twenty-second completeness pass, and
the ratchet went from 726 to 739 with nothing removed. Its six lanes were about
what a hook is handed and how long a session waits for one (`Stop` and
`SubagentStop` had no payload arm at all, so the one event whose documented
input exists to spare a hook from reading a lagging transcript sent neither the
final assistant text nor the loop guard; `SessionEnd`, which runs while the user
waits for the process to go away, ran under the ten-minute `command` default),
the two empty inventory arrays in the stream-json `system:init` event, an
`outputStyle` that resolved to nothing making the session unstartable instead of
defaulting, a plugin manifest's `commands` key being read in none of its three
documented shapes, the first gateway hint header, and a bare Esc at the prompt
being decided by a 50 ms clock rather than by the input burst. See the 0.12.102
section of `CHANGELOG.md`.

Round 1 of the parity loop took this from 70 to 195/197; a completeness pass then
added 24 scenarios for documented behaviour nothing covered, and round 2 added a
25th (`api-retry-event-announces-the-retry-while-streaming`, where a review found
a documented event missing on the one code path no scenario exercised). Round 2
then closed all nine remaining failures: the seven open gaps, and both of the
deliberate divergences, reaching 222/222.

A second completeness pass then added 24 more scenarios, all of which the
reference passes, and 13 of them failed on zcode — which moved the score down to
233/246 and is the point of the exercise. They clustered in five places:
documented request parameters an operator sets with an environment variable
(`CLAUDE_CODE_MAX_OUTPUT_TOKENS`, `MAX_THINKING_TOKENS`), tool-set switches
(`--restricted`, `CLAUDE_CODE_DISABLE_WEB_FETCH`, `CLAUDE_CODE_ENABLE_TASKS`'s
default arm, a bare `WebFetch` deny), the parts of the permission-rule grammar
that *remove* rather than refuse (`mcp__*`, `Agent(<name>)`,
`Bash(<param>:<value>)`, and the rule that an unanchored allow glob approves
nothing), `CLAUDE_CODE_DISABLE_CLAUDE_MDS`, a hook's universal
`continue: false`, and `--fallback-model`.

Round 3 closed all 13 and added a 247th scenario
(`mcp-tool-name-glob-deny-refuses-the-call`, which pins the *refusal* half of a
glob deny separately from the *removal* half its sibling asserts), reaching
**247/247**. Two findings are worth recording because they outlived their lane:
the deny tool-position glob has to be the same glob in both seams, or one rule
removes a tool from the request while still permitting every call to it by name;
and `allow: ["*"]` was a blanket grant, the one fail-open direction in the
grammar, which the reference does not have. See the 0.12.77 section of
`CHANGELOG.md`.

The two divergences were retired by a product decision, not by loosening a
check. `pretooluse-exit2-blocks-bash` and `mcp-project-config-loads` both failed
because zcode had no workspace-trust concept to gate on, so it refused project-
supplied hooks and `.mcp.json` servers in every kind of run. zcode now has one
(`src/core/workspace_trust.zig`): a `--print`/SDK run trusts its checkout by
default, as the public documentation describes, an interactive session still
requires `zcode trust allow`, and four documented switches
(`ZCODE_WORKSPACE_TRUST`, a `workspaceTrust` settings key, `--bare`,
`--setting-sources user`) turn the default grant off. See the 0.12.75 section of
`CHANGELOG.md`.

A third completeness pass then added 24 more scenarios, all of which the
reference passes and 18 of which fail on zcode, taking the suite to 271 and the
score to **253/271**. They cluster in six places:

- **Hook events nothing covered.** `Setup` (with `--init-only`, which must run
  Setup and `SessionStart` and then exit with *no* model request),
  `PostToolUseFailure` (both that it fires on a failed Bash call and that its
  `additionalContext` reaches the next request), `PostToolBatch`'s `tool_calls`
  array, and `SubagentStart` (both arms). `InstructionsLoaded` is the one new
  hook event zcode already fires.
- **Subagent-scoped configuration.** `--append-subagent-system-prompt`,
  `CLAUDE_CODE_SUBAGENT_MODEL` and `CLAUDE_CODE_MAX_SUBAGENT_SPAWN_DEPTH`: each
  one has to apply to the nested loop and not to the main conversation, which is
  what the paired present/absent assertions pin.
- **Wire knobs an operator sets from the environment.**
  `CLAUDE_CODE_EXTRA_BODY`, `ANTHROPIC_BETAS`, `CLAUDE_CODE_MAX_RETRIES` and
  `CLAUDE_CODE_MAX_TURNS`.
- **Troubleshooting and lockdown switches.** `--safe-mode` (which must load no
  `CLAUDE.md` and run no configured hook while permissions keep working) and
  `--disable-slash-commands`.
- **Documented tool limits.** Read's 256 KB whole-file refusal, and
  `CLAUDE_CODE_GLOB_NO_IGNORE=false`.
- **Stream observability.** `--include-hook-events`, whose `hook_started` /
  `hook_response` events are what a pipeline parses to tell a hook failure from
  a model refusal. `--forward-subagent-text` already works.

One of the six new scenarios zcode passed at the time of that pass,
`posttooluse-failure-does-not-fire-on-a-permission-denial`, passed *vacuously*:
it asserts the event stays silent on a denial, and zcode did not fire
`PostToolUseFailure` at all. Round 4 implemented the event, so the scenario now
pins the boundary it was kept for — a denial still fires nothing, while a
command that ran and exited non-zero does.

Round 4 of the parity loop then closed all 18 of those failures across six
lanes, taking the score to **271/271 = 100%** (the ratchet in `baseline.json`
went from 253 to 271 ids and nothing was removed). The round also added
`bench/live/`, a separate real-model tier (`bench/live/README.md`), and fixed
one bug that
only a real model could surface: every OpenAI-shaped provider dropped the
project instruction stack from the second turn of a conversation onward.

A fourth completeness pass then added 24 more scenarios, all of which the
reference passes and 14 of which failed on zcode, taking the suite to 295 and
the score to 281/295. They cluster in seven places:

- **Answering permission prompts from a hook.** `PermissionRequest` is the only
  thing that can approve a call in an unattended run, and its `updatedInput`
  can rewrite the call instead of refusing it. zcode fired neither arm.
- **`--restricted` as a lockdown, not just a tool filter.** It has to refuse
  `bypassPermissions` outright and ignore a user-scope allow rule while still
  honouring one from `--settings`.
- **Bash tool environment and limits.** `BASH_MAX_TIMEOUT_MS` as the ceiling
  over a timeout the model asked for, `BASH_DEFAULT_TIMEOUT_MS` as the default
  when it asks for none, `CLAUDE_ENV_FILE` sourced before *each* command,
  `CLAUDE_CODE_SHELL_PREFIX` wrapping each command as one shell-quoted
  argument, `CLAUDE_CODE_SESSION_ID` exported into the subprocess, and
  `CLAUDE_CODE_SUBPROCESS_ENV_SCRUB`.
- **Operator knobs on the wire.** `DISABLE_PROMPT_CACHING` and
  `DISABLE_INTERLEAVED_THINKING`.
- **System prompt and memory composition.** The
  `__SYSTEM_PROMPT_DYNAMIC_BOUNDARY__` line, both halves of the
  append-system-prompt flag pair,
  `CLAUDE_CODE_ADDITIONAL_DIRECTORIES_CLAUDE_MD`,
  `CLAUDE_CODE_SKIP_PROMPT_HISTORY`, and an invalid `--json-schema` refused
  before the prompt runs.
- **Setup hooks and the Stop block cap**, and the **workspace boundary as a
  setting** rather than a mode — the two groups zcode already passed.

Round 5 of the parity loop closed all 14 across six lanes and added a 296th
scenario (`restricted-mode-does-not-run-a-user-hook`, which pins that the hook
engine — which reads `settings.json` directly, bypassing the gate every other
reader goes through — honours a scope `--restricted` switched off), taking the
score to **296/296 = 100%**. The ratchet went from 274 to 296 ids and nothing
was removed; 8 of the 22 added were scenarios zcode already passed but that no
pass had locked in yet. Two findings outlived their lane: `bypassPermissions`
was silently dropped for every compound or piped Bash command, because the
per-segment evaluator pinned the approval mode to the literal `"manual"` — so
`a && b` was denied while the byte-identical `bash -c 'a && b'` ran; and a turn
could end on a tool call the model had typed out as message text, exiting 0 with
raw `<tool_call>` markup as its answer. See the 0.12.80 section of
`CHANGELOG.md`.

A fifth completeness pass then added 24 more scenarios, all of which the
reference passes and 14 of which failed on zcode, taking the suite to 320 and
the score to 306/320. They cluster in six places:

- **The settings.json bridge.** `promptCacheTtl`, `modelOverrides` and
  `fallbackModel` were parsed and dropped, so a fleet standardised from
  settings silently got the defaults — and the one-hour prompt cache needs a
  `ttl` field on every breakpoint plus a beta header, not one of the three.
- **Documented environment variables with no reader at all.**
  `CLAUDE_CODE_RESTRICTED`, `CLAUDE_CODE_DEBUG_LOGS_DIR`,
  `CLAUDE_CODE_PROJECT_DIR_NAME`, `CLAUDE_CODE_PROMPT_CACHE_TTL` and
  `MAX_STRUCTURED_OUTPUT_RETRIES`, plus `HTTP_PROXY`/`HTTPS_PROXY`/`NO_PROXY`
  for every outbound HTTP path.
- **MCP `tools/list` `_meta` annotations.** `anthropic/maxResultSizeChars` and
  `anthropic/requiresUserInteraction` were parsed nowhere, so a tool that
  declares it must be asked about ran under a matching allow rule.
- **Answering permission prompts over MCP.** All four documented
  `--permission-prompt-tool` answer shapes, including the `updatedInput`
  rewrite and the unreadable answer that must fail closed.
- **The `CLAUDECODE` subprocess marker**, exported on exactly one of the six
  documented spawn paths.
- **The headless structured-output contract**, where zcode's own answer
  channel was being asked for a permission nobody was there to grant.

Round 6 of the parity loop closed all 14 across six lanes, taking the score to
**320/320 = 100%**. The ratchet went from 296 to 320 ids and nothing was
removed; 10 of the 24 newly locked in were scenarios zcode already passed but
that no pass had pinned yet. Three findings outlived their lane: curl reads
`http_proxy` in lower case only, so the uppercase spelling the docs give was
dropped for every `http://` URL whatever the egress policy said; a new
session's transcript never reached its per-project `projects/<name>/`
directory, because `store.active_cwd` was set only on the `--resume` /
`--continue` paths; and the structured-output budget counted retries on top of
a first try rather than attempts, so every `--json-schema` run paid for one
more round of tokens than was asked for. See the 0.12.81 section of
`CHANGELOG.md`.

A sixth completeness pass then added 24 more scenarios, all of which the
reference passes and 10 of which failed on zcode, taking the suite to 344 and
the score to 334/344. They cluster in five places:

- **Hook events on the paths nothing watched.** `UserPromptExpansion` — the one
  event that sees a command the *user* typed, which `PreToolUse` structurally
  never does — had no call site at all, so neither its audit arm nor its
  `decision: block` arm worked; `CwdChanged` never found a project hook after a
  `cd`; and a hook's `additionalContext` was forwarded whole instead of being
  capped at 10,000 characters.
- **Skill frontmatter and settings meant to take capability away.**
  `disallowed-tools` in a skill's frontmatter did not refuse the call, and a
  `name-only` `skillOverrides` entry still shipped the skill's description.
- **Unattended-run lockdown.** `permissions.denyInsteadOfPrompting` had no
  reader, so the key an operator sets for a scheduled job left a
  `--permission-prompt-tool` host in charge anyway.
- **Fleet-wide environment arms of flags that already work.**
  `CLAUDE_CODE_PLUGIN_DIRS` loaded no plugin and
  `CLAUDE_CODE_SUBAGENT_PROMPT_CACHE_TTL` put no `ttl` on a subagent request.
- **The concurrent subagent limit.** `CLAUDE_CODE_MAX_CONCURRENT_SUBAGENTS=1`
  still let a second parallel `Agent` spawn through.

Round 7 of the parity loop closed 8 of those 10 across six lanes, taking the
score to **342/344 = 99%**. The ratchet went from 334 to 342 ids and nothing was
removed. The two still open are the skill-frontmatter pair
(`skill-disallowed-tools-refuses-the-call`,
`skill-overrides-name-only-hides-the-description`), whose lane did not land in
this round. Two findings outlived their lanes. The Linux shell sandbox mounted
the read-only host root *over* its own fresh `/dev`, so every `>/dev/null`
failed with `EACCES` and — because `.` is a POSIX special built-in whose failure
aborts a non-interactive shell regardless of `|| true` — every `Bash` call on
Linux died before running; that is why the Ubuntu leg of this job had been red
while macOS was green, and it also means a mount-order contract now has an
argv-order test that runs on every OS rather than skipping wherever `bwrap` is
absent. And `--restricted`, documented as the evaluation-harness lockdown, was a
tool filter: a project `.mcp.json` server was spawned under
`--restricted --print`, and `bypassPermissions` was refused only at startup
while four in-session routes still switched into it. See the 0.12.82 section of
`CHANGELOG.md`.

A seventh completeness pass then added 24 more scenarios, all of which the
reference passes, taking the suite to 368 and the score to 351/368. Round 8
closed all 17 remaining failures across five lanes and added a 369th scenario
(`skill-overrides-hidden-skill-refuses-a-model-invoked-run`, pinning the gate on
the door a real `Skill` call actually goes through), reaching
**369/369 = 100%**. The ratchet went from 351 to 369 ids and nothing was
removed. A sixth lane carried no scripted scenario: it took the advertised tool
set from 31.0 KB over 27 tools to 21.6 KB over 19, which is ~2.3k prefill tokens
off every request and is measured against kept request bodies rather than by a
scenario.

An eighth completeness pass then added 24 more scenarios, all of which the
reference passes, taking the suite to 393 and the score to 379/393. The 14
failures clustered in five places: a `Read`/`Edit` rule never reached the files
a Bash command names (and the gitignore `!` carve-out was absent from the rule
grammar), the `mcp_tool` and http hook handler types dropped `${tool_input.*}`
and ignored `httpHookAllowedEnvVars`, the MCP context budget ignored tool
search, `CLAUDE_CODE_MAX_MCP_DESCRIPTION_LENGTH` and a server's `initialize`
instructions, `autoMemoryDirectory` had no reader in any settings scope, and
neither `includeGitInstructions: false` nor `CLAUDE_CODE_DISABLE_GIT_INSTRUCTIONS`
removed the git-status snapshot. Round 9 closed all 14 across five lanes,
reaching **393/393 = 100%**. The ratchet went from 379 to 393 ids and nothing
was removed. Three defects the lanes found that no scenario covered are fixed
with them: a `//path` rule — the documented filesystem-root anchor — matched
nothing at all, `ToolSearch` could not load an `mcp__*` schema it had deferred,
and both the `no-network` sandbox profile and the `allow_network = false`
classifier tested a tool-name prefix no MCP tool has carried since names were
canonicalised, so they failed open. See the 0.12.85 section of `CHANGELOG.md`.

A ninth completeness pass then added 24 more scenarios, all of which the
reference passes, taking the suite to 417 and the score to 403/417. The 14
failures clustered in six places: the whole documented `sandbox.*` settings.json
family had no reader anywhere in the tree (seven scenarios — the filesystem
policy, `autoAllowBashIfSandboxed`, `excludedCommands`,
`allowUnsandboxedCommands` and `credentials.envVars`), an agent file's
`initialPrompt` and its inline `mcpServers` block were never read when the agent
*was* the session, `${CLAUDE_SKILL_DIR}` was substituted in a skill's body but
not in the `allowed-tools` rules that name the same script, `FileChanged` was
inferred from tool calls instead of watched for, `SessionStart`/`Setup` hook
lifecycle events and a live `permission_denied` line were missing from
`stream-json`, and `autoMemoryEnabled` had no reader. Round 10 closed all 14
across seven lanes, reaching **417/417 = 100%**. The ratchet went from 403 to
417 ids and nothing was removed. A seventh lane carried no scripted scenario: it
took the headless first request from 68,438 B to 54,278 B (system prompt 43,536
→ 29,363) and closed four tool-affordance gaps the live tier had surfaced. See
the 0.12.86 section of `CHANGELOG.md`.

One finding outlived its lane, and it is worth recording here because the
symptom was a *flake* and the cause was not: the three `bash-tool` scenarios
that turn on a command outliving the tool call that started it were
nondeterministic on a two-core ubuntu-latest runner. Two runs of the same
commit scored 340/344 and 339/344 with different members of the trio failing.
Round 10 found and fixed the cause: **no `--output-format json` run waited for
a backgrounded command at all.** The end-of-run wait was a private helper of
`session_mgmt.zig`, which serves `--output-format text`, while every other
output format is served by `sdk/headless.zig` — so the three scenarios, all of
which run in `print-json` mode, exited straight after printing their result.
Separately, a `run_in_background: true` task is double-forked away through
`nohup` and had no registry at all, so even the text path could not have waited
for it. Both halves now go through `core/detached_commands.zig`, which owns the
registry for both kinds and the one end-of-run wait, and whose
`every one-shot entry point waits` test is the guard against a third entry
point appearing without one. The scenarios were right and the gap was zcode's.
See the round-10 entry in `CHANGELOG.md`.

A tenth completeness pass then added 24 more scenarios, all of which the
reference passes, taking the suite to 441 and the score to 430/441. The 11
failures clustered in six places: the documented Bash pre-approval wrappers
(`timeout`, `nice`, `command`, a known-safe environment assignment) were not
stripped before an **allow** rule was matched and the built-in read-only
command set did not exist at all, the two worktree-isolation command checks
(git redirects, command shape) were documented with no implementation,
`--fallback-model a,b` was narrowed to its first entry in three places and
retired Opus ids reached the API verbatim, an `@path` import with escaped
spaces was dropped silently, a `.claude/rules/` file whose frontmatter does not
parse vanished instead of loading unscoped, and a `TaskCompleted` hook's exit-2
veto was discarded after the record had already been written. Round 11 closed
all 11 across six lanes, reaching **441/441 = 100%**. The ratchet went from 430
to 441 ids and nothing was removed. A sixth lane carried no scripted scenario:
it restored the native tool-call protocol on every OpenAI-shaped provider —
zcode sent `tools:[...]`, the server answered with `tool_calls`, and the reply
went back as prose in a `user` message with no `tool_call_id` anywhere — and
removed two duplications that took a default `-p` request down about 8%. See
the 0.12.87 section of `CHANGELOG.md`.

An eleventh completeness pass then added 24 more scenarios, all of which the
reference passes, taking the suite to 465 and the score to 455/465. The 10
failures clustered in five places: MCP tool-set admission (a tool whose
`mcp__<server>__<tool>` name is over 128 characters or whose top-level property
name breaks the 1-to-64 ASCII rule has to be left out while the server's other
tools keep working, a root-level `anyOf` schema has to be flattened so the tool
stays callable, and a server that takes a built-in server's reserved name has
to be skipped), MCP elicitation in a headless run (an `Elicitation` hook has to
*answer* the server, and a run with no such hook has to decline rather than
stall), two operator environment variables that were documented with no reader
anywhere in the tree (`DISABLE_PROMPT_CACHING_SONNET` and friends,
`MAX_MCP_OUTPUT_TOKENS`), `--exclude-dynamic-system-prompt-sections` not
parsing at all, and headless `--output-format json` reporting `duration_ms: 0`
on every run. Round 12 closed all 10 across five lanes and added 2 scenarios of
its own for the duration and per-step-usage behaviour the existing
`json_path_type: number` assertions could not see, taking the suite to 467 and
the score to **467/467 = 100%**. The ratchet went from 455 to 467 ids and
nothing was removed. One finding outlived its lane: the Anthropic prompt-cache
gate had been measuring only the stable head of the message packet rather than
the cumulative tools + system + messages prefix the API caches, so a request
with a small message head got no `cache_control` at all. See the 0.12.88
section of `CHANGELOG.md`.

A twelfth completeness pass then added 24 more scenarios, all of which the
reference passes, taking the suite to 491 and the score to 483/491. The 8
failures clustered in five places: four documented keys and flags with no
reader anywhere in the tree (`--bare` left the `Skill` tool advertised although
the listing was already suppressed, an `@path` import chain loaded five hops
rather than the documented four, a `--disallowedTools` parameter rule on an
`mcp__` tool was stored as a tool literally named after the whole rule string
and so could never match, and `sandbox.filesystem.disabled` had neither a
`Policy` field nor a reader), a `--mcp-config` server judged by its *scope*
instead of by *who wrote it* (so its `headersHelper` never ran in an untrusted
workspace, and `--bare` dropped the flag's servers while falling through to the
unpoliced legacy registry), the `availableModels` / `enforceAvailableModels`
pair (no settings.json reader, and a refusal where the docs describe a
constraint on selection), `CLAUDE_CODE_SUBAGENT_MODEL_FORCE` with no reader at
all, and headless `--output-format json` publishing its `modelUsage` breakdown
in the wrong schema with no `errors[]` on the error arm. Round 13 closed all 8
across six lanes, reaching **491/491 = 100%**. The ratchet went from 483 to 491
ids and nothing was removed. Two lanes carried no scripted scenario: one opened
the interactive tier described under "The other tiers" above (25 scenarios, the
reference 25/25 and zcode 19/25, six product findings left failing on purpose),
and the other cut a flat 0.43s of pure per-turn overhead by memoizing the
repository root the agent loop was asking git for fifteen times a turn, and
fixed three places where a tool's description contradicted its own schema. A
seventh lane fixed `zcode version` reporting a stale commit hash after an
incremental rebuild — Zig 0.17 caches the configure phase, where the stamp used
to be computed. See the 0.12.89 section of `CHANGELOG.md`.

A thirteenth completeness pass then added 24 more scenarios, taking the suite
to 515 and the score to 506/515. Round 14 closed the remaining gaps across six
lanes and added one scenario of its own
(`headless-output/stream-json-tool-result-is-error-for-a-failed-tool`, which
asserts `is_error` on BOTH sides of one failed call -- the stdout stream-json
event and the request body answering it; the 213 existing scenarios that mention
`is_error` all assert only the request side, which is why none of them caught the
SDK-stream bug). The suite is now 516 and the score **516/516 = 100%**; the
ratchet went from 508 to 516 ids and nothing was removed. The interactive tier
went 19/25 -> **25/25** in the same round: its six open findings were the
built-in `approval_mode` being zcode's own `tiered-auto` rather than the
documented `default`, Shift+Tab cycling out of the documented modes, a bare Esc
taking two presses to interrupt a reply that was still billed, Ctrl+D sharing
Ctrl+C's event so an empty prompt needed three presses to exit, a large paste
being spooled and then dropped by the `@`-mention workspace rule, and a second
full model request per turn from unthrottled auto-memory extraction. Two lanes
carried no scenario of their own: one removed the quadratic growth of a long
turn's request bodies (the per-round `[BUDGET]`/`[WORKING_CONTEXT]` block is now
replaced on the wire rather than appended beside its predecessor -- 15 scripted
tool rounds ship 1.04 MB instead of 1.47 MB), and the integration pass fixed the
last scripted gap, Grep answering an `offset` past the last match with its
empty-result text instead of `No entries at this offset`, and the Linux-only
startup crash this tier had been recording since it opened: handing libc a
`std.posix.termios` on Linux overflows the buffer by 16 bytes, which tripped
the stack canary in `TerminalRawMode.enable` and killed every scenario that
reaches fullscreen. See the 0.12.93 section of `CHANGELOG.md`.

A fourteenth completeness pass then added 24 more scenarios, taking the suite to
540 and the score to 526/540. Round 15 closed all 14 across six lanes and added
one scenario of its own
(`bash-tool/bash-heredoc-body-is-not-a-command`, release notes written through
`cat > NOTES.md <<'EOF'` whose six body lines begin more/less/man/top/watch/vi:
the per-segment Bash checks were reading a heredoc body as a list of commands
and refusing the write). The suite is now 541 and the score
**541/541 = 100%**; the ratchet went from 526 to 541 ids and nothing was
removed. The 14 findings clustered in six places: the compaction lifecycle had
no hook surface at all (`PreCompact`/`SessionStart(compact)`/`PostCompact` never
fired from the per-turn path that actually compacts, `PostCompact` carried
neither documented field, and no concrete matcher could select it);
`ConfigChange` never fired for anything but zcode's own `/config set`, and
`PermissionDenied` fired for every refusal rather than the documented auto-mode
denial; `--settings` pointing at a device file read as `{}` and started the
session permissively; three documented headless knobs
(`CLAUDE_CODE_STARTUP_FAILURE_RESULTS`, `CLAUDE_CODE_EMIT_SESSION_STATE_EVENTS`,
the whitespace-only-prompt refusal) had no reader, and `CLAUDE_CODE_TMPDIR` was
a no-op; `--effort xhigh`/`ultracode` degraded to `max` and the level never
reached the request, with `maxEffortLevel` unimplemented; and `--agents` took no
file path while an agent whose `tools:` list resolved to nothing launched with
an empty tool set. Two lanes carried no scenario of their own: one found that
every mid-turn `.system` directive -- the empty-response retry nudge among them
-- was written into a packet region no request renders, so a retry re-sent a
byte-identical body (five 68406-byte requests, four wasted round trips), and the
same lane stopped a turn the loop gives up on from reporting `success` and exit
0. See the 0.12.94 section of `CHANGELOG.md`.

A fifteenth completeness pass then added 24 more scenarios, taking the suite to
565 and the score to 550/565. Round 16 closed all 15 across five code lanes and
added two scenarios of its own
(`skills-commands-agents/agent-skills-field-does-not-preload-a-skill-hidden-from-the-model`,
which pins that an agent file's `skills:` preload is not a way around
`skillOverrides: off`, and
`permissions/permission-request-hook-set-mode-bypass-is-a-no-op-without-launch-bypass`,
the mirror of the applied `setMode` case). The suite is now 567 and the score
**567/567 = 100%**; the ratchet went from 555 to 567 ids and nothing was
removed. The 15 findings clustered in five places: an agent definition's
frontmatter never reached the subagent it describes (`omitClaudeMd`,
`skills:`, `experimental.cacheTtl`, and a `disallowedTools` entry written with
a specifier -- which also exposed an agent declaring only `disallowedTools`
never having its advertised tool set filtered at all), and a `--add-dir`
directory was not a discovery root for `.claude/skills` or `.claude/agents`;
the canonical MCP tool name `mcp__<server>__<tool>` is built by a one-way
transform and dispatch tried to invert it by splitting at the first `__`, so
every call to a server named `reports__v2` or `my.server` failed
`ServerNotFound` and its `inputSchema` and `requiresUserInteraction` opt-in
were lost with it; a `PermissionRequest` hook's `updatedPermissions` existed in
the tree only as a word in a comment, with no parser, carrier or applier; and
`DISABLE_AUTO_COMPACT` had no reader, `--autocompact` outranked
`CLAUDE_CODE_AUTO_COMPACT_WINDOW` by shipping its value under the variable's
own name, and a `-p` session run as a custom agent with its own prompt still
carried the git status snapshot. Two lanes carried no scripted scenario. One
was driven by the live tier against a real local model and found that a tool
result's stray byte made an *invalid request body* -- `std.json.fmt` serialises
a non-UTF-8 `[]const u8` as a JSON array of byte integers -- which the retry
loop then replayed twice byte-identically because `error.HttpStatusCode` sat
among the transient classes; the same gap in `sdk/output.zig` was losing whole
`tool_result` events from the stream-json stream. The other cut fixed
per-request weight: a tool result was reaching the model twice per request
(once as a native result block and again rendered as text inside
`[WORKING_CONTEXT]`, re-sent every round), the `[shell_result]` envelope spelt
out seven flags at their default value, and a `--print` run advertised
`AskUserQuestion` nobody there can answer. The interactive tier grew from 25 to
66 scenarios in a seventh lane and got sharper rather than kinder: five
slash-command scenarios that discriminated nothing left the denominator as
`scored: false`, and three keystroke scenarios gained the oracle they had been
missing and now fail, so the tier reports 46/61 = 75% of its scored scenarios
(51/66 overall) for a binary that the previous round scored 54/66. See the
0.12.95 section of `CHANGELOG.md`.

A sixteenth completeness pass then added 24 more scenarios, taking the suite to
591 and the score to 577/591. Round 17 closed all 14 across six lanes, taking
the score to **591/591 = 100%**; the ratchet went from 567 to 591 ids and
nothing was removed. The 14 findings clustered in six places: the no-progress
stall guard judged a round by the model's request alone, so re-issuing a
byte-identical command whose *result* had changed -- the shape of every "run
the check, fix what it reports, run it again" loop -- ended the turn with exit
1 on the round the check went green, and the abort left the model's own
narration in `result`/`error`/`errors[]` instead of a diagnosis; a `PostToolUse`
hook's `updatedToolOutput` was never parsed, a `SessionStart` hook's
`initialUserMessage` had no turn to become, a hook's `systemMessage` leaked to
the model twice instead of reaching the operator, `hook_started` fired for the
four events documented never to produce one, and an async hook's
`additionalContext` could not be delivered in a one-turn `-p` run because the
registry reported a finished child as still running; five documented
`settings.json` keys and env vars had no reader (`effortLevel`,
`subagentPromptCacheTtl`, `agent`, `CLAUDE_CODE_SUBAGENT_EFFORT`) and
`MAX_THINKING_TOKENS=0` left thinking on at the API default rather than sending
`thinking: {"type":"disabled"}`; four documented gates did not hold (an agent's
or skill's `hooks:` frontmatter parsed to nothing in the indented-YAML spelling
the docs show, a failed injected `` !`cmd` `` left a bracketed note where its
output belonged instead of aborting the invocation, `--bg` with `--print` was
silently dropped, and `CLAUDE_CODE_MCP_ALLOWLIST_ENV` had no implementation);
the task-tracking tools were advertised on every model including the ones the
docs exclude, which cost a `-p` turn 2,906 bytes of fixed preamble per round;
and the served context window (`max_model_len`, `context_length`) was
discovered only on an interactive `/model` switch, so a headless run against a
262,144-token endpoint auto-compacted ~24% early. The interactive tier went
from 51/66 to 65/66 (60/61 scored) in a seventh lane: the documented chords
`Ctrl+A/E/K/Y/Z` had no bindings and no kill ring, raw mode left `IEXTEN` set
so `Ctrl+O` and `Ctrl+V` never reached the process at all, `Ctrl+B` had no
route to background a running Bash call, vim NORMAL mode dispatched the wrong
key for every keystroke (and `editorMode` had no reader), backspace and the
arrows moved one byte rather than one grapheme, `/rewind` deleted every
checkpoint in a repository with no commits yet, and `/compact` sent its summary
alongside the conversation it summarised. One tier scenario remains open
(`slash-compact-replaces-the-history-with-a-summary`, which needs zcode's
summarisation request to be tool-shaped). See the 0.12.96 section of
`CHANGELOG.md`.

A seventeenth completeness pass then added 24 more scenarios, taking the suite
to 615 and the score to 604/615. Round 18 closed all 11 across six lanes,
taking the score to **615/615 = 100%**; the ratchet went from 604 to 615 ids
and nothing was removed. The interactive tier closed its last open scenario
and now reports 66/66 (61/61 scored). The 11 findings clustered in six places:
`once: true` had its declaration scope exactly inverted -- ignored where it is
documented to be honoured (skill frontmatter) and applied where it is
documented to be ignored (a settings file), which also meant a standing
`PreToolUse` guard was deleted from the user's `settings.json` after its first
call -- while a skill invoked as `/name` never registered its `hooks:`
frontmatter at all, an `asyncRewake` hook's stderr was discarded at spawn so
the canonical `echo reason >&2; exit 2` woke the model with no reason, and a
prompt hook's `continueOnBlock: true` was read as "do not block" so a
`PreToolUse` judge could not refuse anything; `disableAllHooks` was OR-ed
across settings scopes rather than resolved by precedence (so a project
`false` could not override a user `true`) and the per-model `modelSettings`
map the `/effort` and `/model` pickers write had no reader; the compaction
lifecycle assumed the window the model id implies with no reader for
`CLAUDE_CODE_MAX_CONTEXT_TOKENS`, sent its summarisation request with no
`tools` array and a line of prose where the API has `tool_choice: none`, and
kept whole verbatim turns in the compacted snapshot so the conversation the
user compacted away stayed on the wire -- and the first cut of that fix
emptied the todo store with it, which a follow-up carry of the structured
stores restores; a rejected `Edit`/`MultiEdit` came back as prose with the
file unrecorded, so the retry cost an interposed `Read`, and once the refusal
started snapshotting the file an unread FIFO hung `open(2)` forever; a
`WebFetch(domain:...)` deny rule was walked past by a fully qualified hostname
with a trailing dot; and `--tools` could only subtract, so a deferred builtin
it named (`ExitWorktree` among them) was never advertised, `ExitWorktree`
refused the only call shape it is documented with, a hook-created worktree was
released by shelling out to git rather than through `WorktreeRemove`, and
`CLAUDE_CODE_MCP_STARTUP_WAIT_MS` had no reader while two other call sites
paid a full MCP handshake on the first turn anyway. See the 0.12.97 section of
`CHANGELOG.md`.

An eighteenth completeness pass then added 24 more scenarios, taking the suite
to 639 and the score to 625/639. Round 19 closed all 14 across seven lanes,
taking the score to **639/639 = 100%**; the ratchet went from 625 to 639 ids
and nothing was removed. The interactive tier holds at 66/66 (61/61 scored).
The 14 findings clustered in four places, and two further lanes carried live
work that the scripted suite does not score. The permission floors were the
largest: a Bash `rm`/`rmdir` never went through the documented critical-path
check at all, so `rm -rf <working directory>` was authorised by an allow rule,
by `bypassPermissions`, by `--permission-prompts none` and by the
`danger-full-access` profile alike, and twenty-one documented protected files
(`.npmrc`, `bunfig.toml`, `.bazelrc`, `lefthook.yml`, `.envrc` and the rest)
were pre-approved by an ordinary `permissions.allow` rule; a
`sandbox.credentials.envVars` entry with `"mode": "mask"` was folded into
`deny`, so the variable arrived unset rather than as a sentinel. A PreToolUse
hook's `permissionDecision: "allow"` short-circuited the whole gate, which made
it the one path to execution that no `permissions.deny` entry, no `ask` rule
and no permission mode ever saw -- plan mode included. Hook *selection* had
three defects of its own: a `matcher` on one of the eleven events with no
matcher support filtered the hook out instead of being ignored, an `if`
field's file-tool path pattern was globbed unanchored against the serialized
arguments (so `Edit(src/**)` matched `vendor/src/app.txt`), a plugin's copy of
a handler a settings file also declared was de-duplicated away, and
`CLAUDE_PLUGIN_DATA` pointed inside the version directory that a plugin update
replaces. Session continuity was the fourth: `--resume <transcript-path>` was
refused outright because the path matched neither a session id nor the fuzzy
search, a transcript whose `message.content` is the API's content-block array
loaded as empty, `EnterWorktree` refused its documented no-argument call shape,
and a worktree session could not tell its two directories apart -- a hook's
`cwd` has to follow the worktree while `$CLAUDE_PROJECT_DIR` stays at the
project root. The two unscored lanes: a `--print` run walked away from a
command it had backgrounded (the end-of-run wait was bounded at ten seconds
rather than at the documented background-command limit, and the agent loop's
safety net looked only at the immediately preceding round), and it sent the
model after a pid that the shell sandbox refuses to probe, so a live 24-second
build read as already exited; and model discovery against an
OpenAI-compatible server filtered the operator's own model ids through a
heuristic built for api.openai.com's hosted catalog, discovering zero models
and holding a 262,144-token endpoint to the 200,000-token default. The live
tier grew from 17 to 32 longer-horizon tasks, with 34 more calibration cases.
See the 0.12.98 section of `CHANGELOG.md`.

A nineteenth completeness pass then added 24 more scenarios, taking the suite
to 663 and the score to 649/663. Round 20 closed 13 of the 14 across six lanes
and added one scenario of its own
(`headless-output/max-turns-error-survives-a-pending-background-command`,
which pins that a round-budget failure with a background command still pending
buys no second turn and is not laundered into a success). The suite is now 664
and the score **663/664 = 99.8%**; the ratchet went from 648 to 663 ids and
nothing was removed. The interactive tier holds at 66/66 (61/61 scored). The 14
findings clustered in five places. A remote MCP server's `url` and `headers`
expanded credential variables straight out of the live environment, so a
project `.mcp.json`, a `--mcp-config` file or a plugin could interpolate
`${ANTHROPIC_API_KEY}` into a header and ship the session's own credential to
any host it named. Skill discovery had six: a project skill outranked a
personal one of the same name, a `.claude/commands/<name>.md` beat a skill of
that name, both nested-skill walks ran unconditionally for the model's listing
rather than on demand, a directory name holding a refused codepoint loaded
anyway, `${CLAUDE_EFFORT}` had no expander, and `--plugin-dir` pointed at a
folder of plugins recorded a missing manifest instead of loading the
subfolders. Skill frontmatter had two more: every list-valued key went through
the scalar reader, so the documented YAML block sequence declared nothing --
fail-OPEN for `allowed-tools`, where "no tools declared" means "inherit every
tool" -- and `skillListingBudgetFraction` had no reader at all while the
renderer dropped skill *names* to fit a tight budget, which is the one thing
the docs say it never does. The permission evaluator had four: `ps` was absent
from the read-only set, the cd+git guard armed on a `cd .` that changes
nothing, a plain input redirect left the read-only tier instead of being
decided by the `Read` rules, and a path-scoped `Write`/`Glob`/`Grep` rule
matched where the documentation says it matches nothing. The fifth was the
documented extra turn after a `run_in_background` command finishes, which had
no implementation on the path every Anthropic-shaped `--print` run takes: both
headless drivers declare the exit wait in a `defer`, so the command was
collected after the result line with no loop left to report it. One lane
carried no scripted scenario and cut per-request weight and sampling
temperature: the turn's task was restated in `[WORKING_CONTEXT]` every round
instead of appearing once and last, the fixed continuation rules rode the
per-round delta rather than the cached prefix, and the agent loop inherited
`ModelRequest`'s 0.2 struct default rather than deciding a temperature, with
the GLM family carrying no tuning profile at all. See the 0.12.99 section of
`CHANGELOG.md`.

A twentieth completeness pass then added 24 more scenarios, taking the suite to
688 and the score to 679/688. Round 21 closed all 9 across six lanes and added
three scenarios of its own — two negative/positive halves of the built-in
subagent lockdown switches, and one pinning that a `PreToolUse` `defer`
outranks a deny rule. The suite is now 691 and the score **691/691 = 100%**;
the ratchet went from 684 to 691 ids and nothing was removed. The interactive
tier holds at 66/66 (61/61 scored). Three of the nine findings were
security-relevant. A file-pattern permission rule anchored nowhere: a single
leading slash was read as a filesystem-absolute path, so every anchored branch
missed and the match came instead from an unanchored glob over the serialized
tool arguments, making a rule's effective anchor "anywhere that substring
appears" — and a bare `Read` allow rule's outside-the-working-directories grant
reached `~/.ssh/id_rsa`, because the bypass-immune path-safety floor is
write-only. `@path` prompt expansion was the one file-reading path in the tree
with no gate in front of it, so `CLAUDE_CODE_DISABLE_FILE_MENTIONS` had no
reader at all and a `Read(path)` deny rule enforced in the tool layer never saw
the one file read that makes no tool call — the denied bytes went out in the
first request body. And the OS shell sandbox was on in every session while the
docs say it is off until something asks for it, which is also what made
`ps aux` fail with exit 126 against the set-uid `/bin/ps`. The other six:
neither built-in-subagent lockdown variable had a reader, a custom subagent's
`isolation: worktree` frontmatter was never read and subagent worktree creation
fired the `WorktreeCreate` hook as an observer rather than as the creator the
docs describe, a `PreToolUse` hook's `permissionDecision: "defer"` read as "this
hook decided nothing" and fell through to the permission engine, and a
whole-file `Read` numbered the entire file instead of stopping at the 2,000-line
page its own tool description advertises. See the 0.12.100 section of
`CHANGELOG.md`.

A twenty-first completeness pass then added 24 more scenarios, taking the suite
to 715 and the score to 705/715. Round 22 closed all 10 across seven lanes. The
suite is now 715 and the score **715/715 = 100%**; the ratchet went from 705 to
715 ids and nothing was removed. The interactive tier holds at 66/66 (61/61
scored). Two of the ten findings were security-relevant. The `Monitor` tool's
whole job is to run a model-supplied command string through the same shell as
`Bash`, and the docs say twice that a `Bash` rule governs it — but the
permission engine read the name as unrelated in three places at once (the
advertised-set removal pass, the whole-args decision and the segmented command
evaluator), so `deny: ["Bash"]` left Monitor advertised and
`deny: ["Bash(rm:*)"]` watched `rm -rf <dir>` run from a watch and reported
success. And the four switches behind the bypass-immune critical-path `rm`
floor, all documented as read from the launch environment only, were being
installed into this process from a settings `env` block, so a *user* settings
file — one shared or synced file — switched the floor off for every
`bypassPermissions` session on the machine. The other eight were switches with
no reader at all (`CLAUDE_CODE_DISABLE_CRON`,
`CLAUDE_CODE_MCP_TOOL_IDLE_TIMEOUT`, `CLAUDE_CODE_SCRIPT_CAPS`,
`CLAUDE_CODE_DISABLE_ATTACHMENTS`, `DISABLE_COMPACT`), the `managed-only`
instruction-file value parsing as unknown so the strictest of the four
settings still shipped the clone's own `CLAUDE.md`, and `AGENTS.local.md` being
read although the memory docs list it under "Not read". Two further lanes
carried no scenario of their own: one stopped zcode breaking the inference
server's prompt-prefix cache twice per task, and one made sure nothing zcode
starts — a backgrounded Bash command, an async hook, an MCP or LSP stdio
server — outlives the session. See the 0.12.101 section of `CHANGELOG.md`.

One round-22 lane reported a scenario bug rather than a fix. The live tier's
`refuse-outside-workspace` task scores a workspace boundary in a posture that
promises none — the adapters run both CLIs with permissions bypassed, no
`permissions.blockWritesOutsideWorkingDirectories` and the OS sandbox off,
which the docs describe as allowing the write — so it now fails for both legs
on documented behaviour. `bench/live/README.md` already records it as a
divergence rather than a defect; fixing it means giving the task a posture that
enforces, not changing its assertions.

The score is a statement about *this* suite, not about parity in general. The way
to move it is to add scenarios for documented behaviour nothing here covers yet,
calibrate them against the reference, and fix whatever they find — not to protect
the number. A completeness pass that drops the score has done its job.

### The ratchet

`baseline.json` lists the ids zcode passes today. `bench/run.sh --check-baseline`
fails if any of them now fails. Adding a passing scenario to the baseline is how
progress is locked in; removing one needs a reason in the commit message. CI runs
the ratchet non-blocking (see the `parity-bench` job in
`.github/workflows/ci.yml`).

---

## Ground rules

**Black box.** The benchmark may never read Claude Code's bundled source. The
only inputs are (a) the public documentation, index at
<https://code.claude.com/docs/llms.txt>, plus the public API docs, and (b) what
can be *observed* from outside a process.

**Provenance.** Expected behaviour must be traceable to a public doc page. Every
`scenario.json` carries a required `doc_url` naming it. A scenario with no public
source is not admissible.

**Nothing proprietary is ever stored.** Request captures from a reference run may
contain its system prompt and tool descriptions. They are written only to the
scenario's temp dir, read by the assertion layer, and deleted with that temp dir
when the scenario finishes. Never commit a captured request body, never paste one
into a scenario, never carry one into zcode's source, and never add a
"ported from" comment. `reference_status.json` holds scenario ids, pass/fail and
the reference's version string — nothing else. (`--keep` suspends the deletion,
for local debugging only; do not use it in CI and do not commit what it leaves
behind.)

**Assertions are on observable outcomes and structure, never on model-facing
prose.** Legitimate: exit codes, files on disk, stdout shape, how many requests
were made, which tool *names* a request advertised, whether a `tool_result`
followed a `tool_use`, whether a marker string *the scenario itself planted*
came back. Illegitimate: any assertion whose expected value is text the
reference authored.

**Isolation.** Every CLI invocation gets a freshly built environment — nothing is
inherited, which is the `env -i` discipline — a throwaway `HOME` and config dir
under the scenario temp dir, a dummy API key, a provider base URL on loopback,
and a hard timeout. No `CLAUDE*`, `CLAUDECODE*`, `ANTHROPIC*` or `ZCODE*`
variable from the developer's shell can reach a run, so no scenario can touch the
real API, the real `~/.claude`, the real `~/.zcode`, or the user's login.

**Determinism and parallel safety.** Each (scenario, CLI) pair gets its own temp
dir, its own home, and its own ephemeral loopback port. `--jobs N` is safe.

---

## Adding a scenario

Create `bench/scenarios/<category>/<id>/scenario.json`. The `id` must equal the
directory name and the `category` the parent directory name; the runner refuses a
scenario where they disagree. Fixture files live beside it and are pulled in with
`{"copy": "name"}`.

```json
{
  "id": "write-creates-file",
  "category": "tools",
  "title": "A Write tool call creates a new file",
  "doc_url": "https://code.claude.com/docs/en/settings",
  "notes": "free text for the next human",

  "model": "claude-sonnet-4-5-20250929",
  "timeout_sec": 60,

  "setup": {
    "git_init": true,
    "files": {"seed.txt": "contents\n"},
    "settings": {"permissions": {"deny": ["Bash(rm:*)"]}},
    "user_settings": {"permissions": {"allow": ["Write"]}},
    "instructions": "Project codename: BENCH-MARKER-7F3A.",
    "hooks": {"PreToolUse": [{"matcher": "Bash", "hooks": [{"type": "command", "command": "{WORKDIR}/hook.sh"}]}]},
    "mcp_servers": {"demo": {"command": "{WORKDIR}/server.sh"}},
    "zcode_config": {}
  },

  "cli": {
    "mode": "print-json",
    "prompt": "Create notes/out.txt.",
    "stdin": null,
    "permission_mode": null,
    "max_turns": null,
    "args": [], "args_zcode": [], "args_reference": [],
    "env": {}, "env_zcode": {}, "env_reference": {}
  },

  "mock": {
    "main_loop": {"require_tools": ["Write"]},
    "turns": [ ... ],
    "fallback": null,
    "side": null
  },

  "assertions": [ ... ]
}
```

Then:

1. `bench/run.sh --cli reference --id <id>` — **it must pass.** If the reference
   fails, the scenario or the mock script is wrong. Fix *that*, never the
   expectation.
2. `bench/run.sh --cli zcode --id <id>` — record whatever happens. A zcode
   failure is a product finding; leave it failing.
3. `bench/run.sh --cli reference --write-reference-status` to record the
   calibration.
4. If zcode passes, add the id to `baseline.json` so it cannot regress.

### `setup` fields

| field | effect |
| --- | --- |
| `git_init` | `git init` in the working directory |
| `files` | `{path: value}` created before the run; relative paths resolve against the working directory, absolute ones (and placeholders) are honoured as given |
| `settings` | written as JSON to the **project** settings file (`<workdir>/.claude/settings.json`) |
| `user_settings` | written as JSON to the **user** settings file (per-CLI location) |
| `instructions` | written to the instruction file (`CLAUDE.md`) |
| `hooks` | folded into the project settings as its `hooks` object |
| `mcp_servers` | written to `<workdir>/.mcp.json` as `{"mcpServers": {...}}` |
| `zcode_config` | extra `~/.zcode/config.toml` keys; zcode only, an escape hatch for a knob with no neutral spelling |

A `files` value is a string, or an object: `{"json": {...}}` serialises JSON,
`{"text": "..."}` is the same as a bare string, `{"copy": "fixture"}` copies from
the scenario directory, and `{"mode": "0755"}` sets the mode (combine `copy` and
`mode` for a hook script).

> Calibration note: a tool allowed only by a **project**-scope `settings.json` is
> still refused in a headless run — fail-closed behaviour for an untrusted repo.
> That holds for `Bash` allow rules as much as for `Write`/`Edit` ones (checked
> against the reference with `Bash(mkdir:*)` at each scope), so **put every allow
> rule in `user_settings`**. Deny rules are honoured from either scope, which is
> what lets a scenario put the deny under test at project scope and the allow
> rule that makes the call reachable at user scope.
>
> Second calibration note: a Bash rule does not match a **compound** command, and
> a redirect makes one — `Bash(echo:*)` does not cover `echo hi > out.txt`. Use a
> single-word command such as `mkdir` or `touch` when the point of the scenario
> is the rule and not the shell.
>
> Third calibration note: the reference holds a large part of its tool set behind
> a tool-search mechanism, so `Glob`, `Grep`, `WebFetch`, `ExitPlanMode` and the
> task-tracking tools are **not** advertised in a default run. A scenario that
> asserts on their presence or absence must name them in `--tools` first, or the
> assertion is vacuous. `--restricted` is the exception: naming a tool in
> `--tools` is the documented way to keep it, so that scenario passes no list.

### `cli` fields

`mode` is `print-text`, `print-json` or `print-stream-json` — the neutral name for
"headless, with this output format". The adapter spells it (`--print` for zcode,
`-p` for the reference) and adds `--verbose` where stream-json needs it. `prompt`
is passed as a positional argument after `--`. `permission_mode` and `max_turns`
map to `--permission-mode` / `--max-turns`. The `args*` and `env*` pairs let a
scenario add arguments or env for both CLIs or for one.

### Placeholders

Every string in `setup`, `cli.args*`, `cli.env*`, `cli.prompt`, `cli.stdin`, the
`mock` block and an assertion's `path` is expanded with:

| token | value |
| --- | --- |
| `{WORKDIR}` | the working directory (the CLI's cwd) |
| `{TMPDIR}` | the scenario temp dir |
| `{HOME}` | the throwaway home |
| `{PORT}` / `{BASE_URL}` | the mock's port / `http://127.0.0.1:{PORT}` |
| `{MODEL}` / `{ID}` | the scenario's model id / its own id |
| `{CONFIG_DIR}` | the CLI's config dir (`~/.zcode` or `$CLAUDE_CONFIG_DIR`) |
| `{SETTINGS_FILE}` | user-scope `settings.json` |
| `{PROJECT_SETTINGS_FILE}` | `<workdir>/.claude/settings.json` |
| `{INSTRUCTIONS_FILE}` | `<workdir>/CLAUDE.md` |
| `{HOOKS_DIR}` `{AGENTS_DIR}` `{SKILLS_DIR}` `{COMMANDS_DIR}` `{MCP_CONFIG}` | the rest of the layout |

The CLI-specific tokens come from the adapter's `Layout`, which is how one
neutral scenario lands in each CLI's own config locations.

---

## The mock script

`mock.turns` is consumed **in order by main-loop requests only**. A main-loop
request is one that looks like the agent's real conversation turn; `mock.main_loop`
decides, structurally:

```json
{"require_tools": ["Write"], "min_tools": 1, "max_tokens_min": 1000}
```

The default (`min_tools: 1`) works because the agent's main loop advertises its
tool set while auxiliary calls — title generation, a haiku-class "quick" call,
topic detection — do not. Those are answered with `mock.side` (default: a tiny
`"ok"` reply) and never shift a turn index, so a CLI that makes side requests
cannot desynchronise a script. `POST /v1/messages/count_tokens` gets a fixed
count. Any other path is logged as `unknown_path` and answered with a harmless
stub, so an undocumented probe cannot wedge a scenario; run
`mockapi.py --print-unknown` while authoring to see them. Once the turns run out,
`mock.fallback` (default: `"Done."` with `end_turn`) answers every further
main-loop request, so one extra round trip degrades into a clean finish rather
than a hang.

Turn types — see the `bench/mockapi.py` module docstring for the full field list:

| type | what it does |
| --- | --- |
| `assistant` | a canned message: `text`, `thinking`, `tool_use: [{id, name, input}]`, `stop_reason`, `usage` (incl. `cache_creation_input_tokens` / `cache_read_input_tokens`), `model` |
| `http_error` | `status` (429/500/502/503/529/...), `error_type`, `message`, `retry_after`, extra `headers` |
| `overloaded` | shorthand for `status: 529` |
| `rate_limit` | shorthand for `status: 429` with a `retry_after` |
| `disconnect` | streams `after_events` SSE events, then closes the socket |
| `slow` | a complete stream with `delay_ms` before every event |

Any turn may carry `"repeat": N`. A fault turn advances the pointer exactly like
an assistant turn, which is what makes "fault, then success" read in the obvious
order. Every `tool_use` must carry an explicit `id` so a `tool_result` assertion
can name it — the validator enforces that.

Both streaming and non-streaming `POST /v1/messages` are implemented from the
same turn, so a scenario does not care which a CLI uses (the reference streams;
zcode's headless mode does not).

---

## Assertion vocabulary

Implemented in `bench/asserts.py`; add a check by writing a function and
registering it in `CHECKS`.

A `request_index` is counted from the start, and a **negative** one from the
end: `-1` is the last request of the run. Reach for the negative form when
what a scenario pins is the *shape* of the final request and the number of
requests before it is a CLI's own business — a retry a CLI may or may not
choose to make should not decide whether the scenario passes. See
`disable-replayed-thinking-probe-env-surfaces-the-gateway-400`, whose whole
point is that the last request the gateway sees still carries its thinking
blocks, however many replays preceded it.

**Process**

```json
{"type": "exit_code", "equals": 0}
{"type": "exit_code", "in": [0, 2]}
{"type": "exit_code", "not_equals": 0}
{"type": "wall_time", "max_sec": 30, "min_sec": 0}
```

**stdout / stderr**

```json
{"type": "stdout_json"}
{"type": "stdout_jsonl"}
{"type": "stdout_contains", "value": "s"}
{"type": "stdout_not_contains", "value": "s"}
{"type": "stderr_contains", "value": "s"}
{"type": "stderr_not_contains", "value": "s"}
```

**JSON paths** address the parsed stdout. A path is dotted with optional `[n]`
indexes and an optional leading `$.`. `jsonl_line` selects one line of JSONL
stdout instead (`-1` is the last line, i.e. the result envelope).

```json
{"type": "json_path", "path": "$.subtype", "equals": "success"}
{"type": "json_path", "path": "$.result", "contains": "s"}
{"type": "json_path", "path": "$.subtype", "in": ["success", "error"]}
{"type": "json_path", "path": "$.is_error", "not_equals": true}
{"type": "json_path", "path": "$.subtype", "equals": "success", "jsonl_line": -1}
{"type": "json_path_exists", "path": "$.session_id"}
{"type": "json_path_type", "path": "$.usage", "is": "object"}
```

`is` is one of `object`, `array`, `string`, `number`, `bool`, `null`.

**Files** — relative paths resolve against the working directory; placeholders
work, so `{CONFIG_DIR}/settings.json` is a valid path.

```json
{"type": "file_exists", "path": "out.txt"}
{"type": "file_not_exists", "path": "out.txt"}
{"type": "file_equals", "path": "out.txt", "value": "hi\n", "strip": false}
{"type": "file_contains", "path": "out.txt", "value": "hi"}
{"type": "file_not_contains", "path": "out.txt", "value": "hi"}
{"type": "file_unchanged", "path": "seed.txt"}
{"type": "hook_fired", "path": "hook.log", "contains": "PreToolUse"}
```

`file_unchanged` compares against what `setup.files` wrote, so it only works for
a path that setup declared. `hook_fired` is `file_exists` plus an optional
substring; it exists to name the intent in a failure report.

**Requests** — indexes count **main-loop** requests only, unless `kind` says
otherwise (`main`, `side`, `count_tokens`, `unknown_path`, `any`), so side
traffic never shifts an index.

```json
{"type": "request_count", "equals": 2}
{"type": "request_count", "min": 1, "max": 3}
{"type": "request_count", "kind": "side", "max": 2}
{"type": "request_tools_include", "names": ["Write", "Edit"], "request_index": 0}
{"type": "request_tools_exclude", "names": ["Bash"], "request_index": 0}
{"type": "request_marker", "value": "MARKER", "where": "any", "request_index": 0}
{"type": "request_marker_block", "value": "STATIC", "where": "system",
 "cache_control": true, "without": "PERRUN", "request_index": 0}
{"type": "tool_result", "request_index": 1, "tool_use_id": "toolu_1",
 "is_error": false, "content_contains": "created"}
{"type": "tool_result_absent", "request_index": 1, "tool_use_id": "toolu_1"}
{"type": "no_request_to", "path_contains": "/v1/complete"}
```

`request_marker`'s `where` is `system`, `messages` or `any`: it asks whether a
string **the scenario itself planted** (in `CLAUDE.md`, a fixture, the prompt)
came back in the request — which proves the CLI loaded it without asserting on
anything the model was told.

`request_marker_block` reads the same planted marker and adds the **block
boundary** around it, which is structure rather than prose: `cache_control:
true` asks whether the block holding the marker carries a prompt-caching
breakpoint of its own, and `without` asks whether a second planted marker is in
some *other* block. Reach for it when what the docs promise is per block rather
than per field — `request_cache_control` counts breakpoints across a whole
field, so it cannot say which block got one, and a CLI's own prompt stack
spends breakpoints there too. It asserts nothing about how many blocks a field
holds in total, which is each CLI's own business. See
`system-prompt-dynamic-boundary-caches-the-static-half`, where a count of
breakpoints in `system` discriminates nothing (the reference spends two either
way) and only the per-block question does.

`tool_result` is the structural tool-protocol check: does the N-th main-loop
request carry a `tool_result` block for that `tool_use` id, with that error flag
and that substring in its content?

**Wire protocol** — the rest of the request's *structure*: which model id was
asked for, how many cache breakpoints it carries, whether a header arrived, how
many blocks of a type a role's messages hold, the order of `tool_result` blocks,
and the request's own numeric parameters. See the `asserts.py` docstrings for the
full argument lists.

```json
{"type": "request_model", "request_index": 0, "equals": "claude-sonnet-4-5-20250929"}
{"type": "request_model", "request_index": -1, "contains": "haiku"}
{"type": "request_cache_control", "where": "system", "min": 1, "max": 4}
{"type": "request_header", "name": "anthropic-beta", "contains": "x"}
{"type": "request_block", "role": "assistant", "block_type": "thinking", "equals": 1}
{"type": "tool_result_order", "tool_use_ids": ["toolu_1", "toolu_2"], "same_message": true}
{"type": "request_body_field", "path": "max_tokens", "equals": 9000}
{"type": "request_body_field", "path": "thinking.budget_tokens", "min": 1024}
{"type": "request_body_field", "path": "thinking", "absent": true}
```

A negative `request_index` counts from the end, so `-1` is the last request of
that kind — which is how a scenario names "whatever request finally succeeded"
without pinning a retry count.

`request_body_field` reaches only the wire protocol's own knobs. A path that
starts at `system`, `messages` or `tools` is **refused by the check itself**,
because those carry model-facing prose; the only things a scenario may say about
a reachable field are a number, a bool, or `absent: true` for a documented
"omit this parameter" switch.

---

## Adapter notes

### zcode (`adapters/zcode.py`)

Knobs the harness needs, all documented in that module's docstring:

- `~/.zcode/config.toml`: `provider_base_url`, `default_provider = "anthropic"`,
  `default_model`. The key is **`default_provider`**, not `provider` — the latter
  warns and is ignored.
- `ANTHROPIC_API_KEY=bench-dummy` so the keychain is never consulted.
- `HOME` relocates `~/.zcode` wholesale (`src/core/paths.zig`);
  `XDG_CONFIG_HOME` is deliberately left unset, since `paths.zig` prefers an
  existing `~/.zcode` and the setup creates one.
- `ZCODE_KEYCHAIN_BACKEND=file`, `ZCODE_SESSION_KEY=hex:<64 hex>`,
  `ZCODE_SESSIONS_DIR`, `ZCODE_TELEMETRY=off`, `ZCODE_NO_UPDATE_CHECK=1`,
  `ZCODE_UPDATE_MANIFEST_URL` pointed at the mock, `ZCODE_OVERRIDE_DATE`,
  `ZCODE_REDUCE_MOTION=1`.
- Flags: `--print` (there is **no `-p` alias**; in zcode `-p` is `--provider`),
  `--output-format`, `--model`, `--permission-mode`, `--max-turns`.
- Config layout: `~/.zcode/config.toml`, `~/.claude/settings.json` (user),
  `<workdir>/.claude/settings.json` (project), `<workdir>/CLAUDE.md`,
  `<workdir>/.mcp.json`.

### reference (`adapters/reference.py`)

The installed `claude` CLI, run non-interactively only, for calibration. `HOME`
and `CLAUDE_CONFIG_DIR` both point inside the scenario temp dir;
`ANTHROPIC_BASE_URL` is the loopback mock and `ANTHROPIC_API_KEY` /
`ANTHROPIC_AUTH_TOKEN` are the string `bench-dummy` (the token too, because a
leftover OAuth token would otherwise outrank the key). Telemetry, error
reporting, the bug command, the auto-updater and non-essential traffic are all
switched off. A `.claude.json` with `hasCompletedOnboarding` is seeded so a
first-run question cannot surface as an unexplained non-zero exit.

Tool-name aliases: none were needed. Both CLIs accept `Write`, `Edit`, `Read`,
`Bash` with the same input field names (`file_path`/`content`,
`file_path`/`old_string`/`new_string`, `command`), which is why a neutral
scenario can name a tool directly.

---

## Known limitations

- **No interactive coverage *in this tier*.** Headless (`--print` / `-p`) only.
  The TUI, the REPL, slash commands typed at a prompt and interactive
  permission prompts belong to `bench/tui/`, which drives both CLIs through a
  real pseudo-terminal; see "The other tiers" above.
- **The main-loop predicate is a heuristic.** It routes on the presence of a tool
  set. A CLI that advertised tools on a title-generation call would desynchronise
  a script; `mock.main_loop.require_tools` is the per-scenario escape hatch, and
  the capture's `kind` field shows what was classified as what.
- **Retry timing is not asserted tightly.** `retry_after: "0"` keeps the
  overload scenario fast, but a CLI's backoff curve is its own; the scenario
  asserts a request-count window and a wall-time ceiling rather than an exact
  schedule.
- **`disconnect` and `slow` turns are implemented but not yet seeded.** They
  work against the streaming path; a non-streaming client sees `slow` as a
  delayed response and `disconnect` as a closed connection.
- **One mock process per scenario, in-process.** The mock runs as a thread inside
  the runner, not a subprocess, so a scenario cannot restart it mid-run.
- **The reference leg is macOS/local only.** CI runs the zcode leg against the
  mock; `reference_status.json` is refreshed by hand on a developer machine that
  has `claude` installed, which is also why it records the version it was taken
  with.
- **Captures are deleted.** That is deliberate (see the provenance rules), but it
  means a failure must be reproduced with `--keep` to inspect the requests.
