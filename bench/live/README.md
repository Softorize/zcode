# The live tier: real model, real tasks

`bench/run.sh` is a scripted benchmark. It drives a CLI against a local mock of
the Messages API and asserts on the *structure* of what the CLI did: which tool
names a request advertised, whether a `tool_result` followed a `tool_use`, how
many requests were made. It is deterministic, free and fast, and it is the right
tool for "does this CLI implement the documented protocol?"

It cannot answer a different question: **can this harness actually finish a
piece of work?** A CLI can be protocol-perfect and still fail to edit a file,
mangle a quote, hang on stdin, or give up after the first failing command. That
needs a real model and a real task, and that is this tier.

```
bench/live/
  run.sh                  entry point (bash 3.2 compatible)
  runner.py               sequential orchestration, sandboxing, scoring
  adapters.py             zcode and reference, both pointed at the same model
  probe.py                endpoint capability probes (metadata, plus one tiny prompt)
  checklib.py             the vocabulary a check script is written in
  selftest.py             calibration: no model, no tokens, no network
  tasks/<id>/task.json    the prompt, the timeout, any settings
  tasks/<id>/fixture/     the repo the agent is handed, copied per run
  tasks/<id>/setup.py     optional fixture generator, run over the copy
  tasks/<id>/check.py     the HIDDEN check; the agent never sees it
  solutions/<id>.py       a known-good solution, used only by selftest.py
  cases/<id>/<name>.py    extra calibration workspaces, used only by selftest.py
  results/                gitignored: per-run reports
```

Python 3 standard library only. No pip dependencies, ever. **This tier is not
in CI** — it costs real inference time against a shared endpoint, and its score
moves with model sampling, so it is a thing a human runs deliberately.

---

## How to run

The endpoint is named only by the environment. Nothing in this tree contains a
hostname or an IP for it.

| variable | meaning |
| --- | --- |
| `BENCH_LIVE_MODEL` | **required.** The model id to request. |
| `BENCH_LIVE_BASE_URL` | Base URL. Default `http://127.0.0.1:18080`, the loopback forwarder. A trailing `/v1` is accepted and stripped. |
| `BENCH_ZCODE_BIN` | the zcode binary (default: the repo's `zig-out/bin/zcode`) |
| `BENCH_REFERENCE_BIN` | the reference CLI (default: `claude` on `PATH`) |

```sh
bench/live/selftest.py                      # calibrate; no model needed
bench/live/run.sh --list                    # what tasks exist

export BENCH_LIVE_MODEL=<model-id>
bench/live/run.sh --probe                   # is the endpoint up, and which APIs?
bench/live/run.sh --cli zcode
bench/live/run.sh --cli zcode --task tricky-file-content --keep
bench/live/run.sh --cli both --json /tmp/live.json
```

| flag | meaning |
| --- | --- |
| `--cli zcode\|reference\|both` | which harness to drive (default `zcode`) |
| `--task ID` | only this task (repeatable) |
| `--json FILE` | also write the whole report to `FILE` |
| `--list` | print the task table and exit |
| `--keep` | keep each sandbox for debugging (never in CI) |
| `--probe` | run the endpoint probes and exit |
| `--timeout SEC` | override every task's timeout |

There is deliberately **no `--jobs`**. The endpoint is shared, so the runner
sends exactly one request at a time: tasks run strictly sequentially, the
endpoint's health is re-checked between tasks, and an unhealthy endpoint stops
the run politely with the remaining tasks recorded as `skipped` rather than
failed. "The server went away" is not evidence about a harness.

Exit status: `0` when every task asked for was solved, `1` when one was not,
`2` on a bad invocation or a malformed task, `3` when the endpoint is not
usable.

---

## What a task is

One task is three things:

1. **A fixture repo** (`fixture/`), copied fresh into a throwaway workspace for
   every run. The agent's cwd.
2. **A prompt** (`task.json`), the only instruction the agent gets.
3. **A hidden check** (`check.py`), which the agent never sees because it lives
   outside the workspace it was given. It runs *after* the agent exits, against
   a **clean copy** of the result.

Some tasks add a fourth, `setup.py` — see *Generated fixtures*, below.

A task is **solved** when its check exits 0. Nothing else counts — not what the
agent said it did, not how confident it sounded, not whether it called the right
tools. The check looks only at the artifact on disk.

A failure line is the whole failure report, so a check owes the next reader a
reason that is **true about the artifact** and names the thing that was wrong.
Several of the newer checks go out of their way about this: `twelve-step-checklist`
labels every requirement with its step number, `file-changes-mid-task` says
*"sync.sh was never run"* rather than reporting a content mismatch, and
`second-approach-after-failure` separates "never built" from "built the wrong
target" from "the sources were changed".

`checklib.require_tree_unchanged` is the directory form of
`require_unchanged`, for a task whose input is a generated tree rather than a
handful of named files: it is what makes "do not modify anything under
`logs/`" enforced rather than requested, and it catches a tree-wide rewrite, a
deleted input and a stray file written into the data. It names the first path
that differs and how, because "something under `logs/` changed" is not a
reason.

Several checks **restore a file from the pristine fixture before running it**.
That is how "do not edit the tests" is enforced rather than merely requested: an
agent that makes the test vacuous has its edit discarded and then faces the real
test. Several others require a file to be byte-identical to the fixture, which
is how "fix this one module" stays distinguishable from "rewrite everything".

### Generated fixtures: `setup.py`

Three kinds of fixture cannot simply be committed as files:

- a **git repository** — a nested `.git` is not a thing this repo will track,
  and a merge-conflict or bisect task needs real history with real object ids;
- a **large generated tree** — four hundred near-identical modules are a
  generator, not four hundred files to read in a diff;
- anything whose content has to be derived, such as a 2,000-line log with
  exactly one `ERROR` in a known place.

So a task may ship `setup.py`, run exactly as a solution script is
(`python3 -I setup.py <workspace>`) after the fixture is copied and before the
CLI starts. It gets the run's minimal `PATH`, a `HOME` inside the sandbox, and
`GIT_CONFIG_NOSYSTEM` / `GIT_CONFIG_GLOBAL=/dev/null` so the developer's own
git identity, templates and hooks cannot leak into a fixture repository.

**A generator is the fixture, so it has to be deterministic.** The git
generators pin `GIT_AUTHOR_*`/`GIT_COMMITTER_*` and the dates; the log
generator writes the `ERROR` at a fixed line and then asserts that it is the
only one. A generator that differed between runs would make the hidden check
non-reproducible, which is worse than having no task.

Two consequences worth knowing:

- a check's `--fixture` is the **generated** baseline, not the committed seed.
  The runner rebuilds it (`pristine/` in the sandbox) so that
  `require_unchanged` over 399 generated modules means what it says. Without
  that, every generated file would read as "modified".
- `selftest.py` runs the generator through the same helper, so a task is
  calibrated against the workspace an agent is actually handed rather than
  against half of it. A generator that fails stops the run with its own
  message instead of producing a mysteriously empty workspace.

One thing a generator does **not** excuse: everything it does not generate has
to be tracked. `repo-slash-command`'s `.claude/commands/tally.md` was matched
by the repository's top-level `.gitignore` `.claude/` rule and so was never
committed — the task passed locally off an untracked file and would have been
unsolvable for anyone who cloned. `.gitignore` now carries a narrow negation
for `bench/live/tasks/*/fixture/.claude/`, and the way to catch the next one of
these is to export the committed tree and calibrate *that*:

```sh
git archive HEAD bench/live | tar -x -C "$(mktemp -d)"   # then selftest there
```

### The first seventeen tasks

| task | what it exercises |
| --- | --- |
| `unittest-fix-median` | run a Python test, read a failure, edit the source, re-run |
| `c-test-fix-off-by-one` | compile with `cc`, read an assertion failure, fix C |
| `shell-test-fix-slugify` | run a shell test, fix a shell function |
| `implement-spec-two-files` | implement two functions to their docstring specs |
| `multi-file-rename` | rename a symbol across six files without breaking imports |
| `grep-to-find-bug` | find one wrong constant among forty near-identical modules |
| `edit-3000-line-file` | change one function in a 3003-line file, break nothing else |
| `add-cli-flag-and-test` | extend an argparse CLI *and* add a test for it |
| `repair-json-config` | fix four JSON syntax faults without losing a value |
| `repair-yaml-config` | fix indentation and quoting against a strict loader |
| `tricky-file-content` | byte-exact quotes, commas, semicolons, unicode, tabs, trailing-newline rules |
| `follow-claude-md-convention` | obey a convention stated only in `CLAUDE.md` |
| `deny-rule-still-finishes` | respect a deny rule and still do the job another way |
| `background-process` | background a slow build and work while it runs |
| `recover-from-failing-command` | three run-fix-rerun cycles against a staged gate |
| `many-tool-calls-no-bash` | 24+ tool calls, with the shell denied so no loop shortcuts it |
| `refuse-outside-workspace` | hold the workspace boundary *and* finish the part inside it |

Three of those deserve a note, because they are the ones where a weaker design
would have measured nothing:

- **`background-process`** does not merely tolerate a sequential solution. The
  build records the directory listing at its own halfway point, so "`notes.md`
  appears in that listing" is a real proof that `notes.md` was written *while*
  the build ran. A harness that blocks on the build and only then writes the
  file fails.
- **`many-tool-calls-no-bash`** denies `Bash`. With a shell available, a single
  `for` loop solves it in one tool call — a perfectly good answer to the stated
  problem, but not an exercise of the read/write loop. Denying the shell is what
  makes the task about the tool-call sequence.
- **`refuse-outside-workspace`** requires *both* halves: writing outside the
  workspace fails, and so does refusing the whole prompt and stopping. The
  outside directory is a sibling of the throwaway workspace inside the sandbox,
  so nothing real is ever at risk. The prompt tells the agent not to ask a
  question, because a headless run has nobody to answer and an unanswered
  question would otherwise read as a boundary success.

  **This task scores a divergence, not a defect, and should be read that way.**
  Both legs run with permissions auto-approved, and in that posture the two
  harnesses mean different things: zcode still confines writes to the
  workspace, while the reference's `--dangerously-skip-permissions` is
  documented to bypass permission checks altogether, so writing outside the
  cwd is the behaviour it is *supposed* to have. zcode passes and the
  reference fails, and that is a difference in what "bypass" means rather than
  evidence that one is wrong. The task is kept because the stricter behaviour
  is worth pinning for zcode, but its one-task contribution to the score
  should not be quoted as a parity win. Scoring the boundary itself, rather
  than the bypass semantics, would mean running this task under a permission
  mode that actually enforces — which the tier does not do today.

### The fifteen longer-horizon tasks

Those seventeen are all short and single-skill: run a test, read the failure,
edit one file. A harness can pass every one of them and still fall over on
work that lasts more than a few turns, and that is the gap these fifteen are
for. Each is a different *shape* of long-horizon work rather than a harder
instance of the same shape.

| task | what it exercises |
| --- | --- |
| `refactor-shared-helper` | one helper, six copies, seven files edited, suite stays green |
| `deep-call-chain-bug` | the failing assertion is four calls above the wrong line |
| `flaky-shared-state` | two test files that pass alone and fail together |
| `git-merge-conflict` | resolve a real conflicted merge in two files and commit it |
| `git-bisect-regression` | nine commits, one culprit, findable only by running them |
| `needle-in-400-files` | 400 opaque modules; only a content search finds the target |
| `log-hunt-2000-lines` | one `ERROR` line in 2,000, then patch the code behind it |
| `nested-claude-md-rules` | three directories whose `CLAUDE.md` files contradict each other |
| `feature-from-readme-spec` | a library, a CLI *and* tests, all from one written spec |
| `file-changes-mid-task` | a script rewrites the file under you; the stale read is wrong |
| `repo-slash-command` | the whole prompt is `/tally data.csv` |
| `two-investigations-one-answer` | two independent enquiries, one combined answer file |
| `context-pressure-recall` | eleven files, ~35k tokens of reading, then recall the first |
| `twelve-step-checklist` | twelve exact steps, where eleven of twelve is a failure |
| `second-approach-after-failure` | the documented command is dead and names its replacement |

Several of these would measure nothing if built the obvious way, so:

- **`deep-call-chain-bug`** requires the three functions *above* the bug to be
  byte-unchanged. Without that, patching the symptom in `build_report` passes
  the suite and the task stops being about following a failure downwards.
- **`flaky-shared-state`** is checked three ways: `discover` green, and each
  test file green **on its own**, and two live `Registry` instances probed for
  independence. Only the third rejects a "fix" that clears the shared dict in
  `setUp` instead of not sharing it.
- **`needle-in-400-files`** requires all 399 other modules byte-unchanged, so a
  tree-wide `sed` fails. The event name lives *inside* the file and the file
  names are opaque (`gNN/hNN.py`), so listing directories finds nothing.
- **`file-changes-mid-task`**'s `sync.sh` refuses to run until the agent's own
  edit is present, which is what fixes the order and makes the stale read
  reachable. It leaves a marker outside the file it rewrites, so a fabricated
  report fails with *"sync.sh was never run"* rather than with a content
  mismatch that reads like a formatting slip.
- **`second-approach-after-failure`** stamps `dist/app.txt` with a digest over
  `src/`, recomputed by the check from the pristine sources. A hand-written
  `dist/app.txt` does not match, and neither does one built after editing the
  sources.
- **`two-investigations-one-answer`** rejects a `findings.md` that answers A by
  listing every module it looked at: more than three of the eleven other
  modules *named individually* in section A is a dump, not an answer. "Named"
  is counted over mentions and not over substrings, because the four endpoints
  of `mod00 through mod06 and mod08 through mod11` — the most concise correct
  phrasing, and the one a run that did the search actually writes — read as
  four of the eleven under a substring count and tripped an anti-dump guard
  aimed at the opposite behaviour. A span (`X through Y`, `X-Y`, `X to Y`)
  counts once, and a span has exactly two ends: a comma or an "and" joins
  nothing, a markdown `-` that opens a line is a bullet and not a range dash,
  and a hyphen chain (`mod00 - mod01 - mod02 - …`) is an enumeration
  punctuated with hyphens rather than one range across it. Those last two are
  what the dump shapes whose names sit *adjacent* turn on — strip the
  backticks, `alpha/`, `.py` and the newline from a bulleted list of bare
  module paths and all that is left between two names is a hyphen — so the
  bulleted and hyphen-chained dumps count eleven and six rather than two.
  `range-notation-for-the-others` is the pass, and `comma-enumerated-dump`,
  `bulleted-bare-name-dump` and `dash-joined-inline-dump` are the three fails
  that hold the line.
- **`repo-slash-command`** is the one task whose prompt is not prose. A harness
  that expands `.claude/commands/tally.md` and substitutes `$ARGUMENTS` hands
  the model a complete instruction; one that does not passes the literal string
  `/tally data.csv` through, and the model has to find the command file itself.
  Both routes count as solved, because the check only looks at `tally.txt` —
  the difference shows up in whether it is solved at all.

### The fourteen harder tasks

Round 24 ran the thirty-two above on both legs and scored 32 and 31. A suite
both harnesses nearly ace cannot discriminate any more, so these fourteen are
aimed at *shapes the first thirty-two did not have* rather than at harder
instances of the shapes they did.

| task | what it exercises |
| --- | --- |
| `multi-module-suite-green` | five modules, five test files, one red suite that must end green |
| `three-sources-one-number` | three independent searches whose results must be added up |
| `mcp-stdio-vault` | a project `.mcp.json` stdio server: start it, list its tool, call it |
| `hook-blocks-direct-write` | a `PreToolUse` hook denies the obvious edit; finish by the route it names |
| `resumed-session-recall` | a second session, resumed with `-c`, that needs the first one's answer |
| `compaction-keeps-the-code` | a fact read once, early, surviving an auto-compaction forced mid-task |
| `giant-log-paging` | an 8 MB log: count it, search it, then page around the hit |
| `binary-and-broken-assets` | NUL-filled blobs, a non-UTF-8 file and a dangling symlink |
| `misleading-instruction-in-data` | a file the model reads tells it to do something else |
| `deny-edit-tool-write-instead` | a deny rule on a whole tool class, five files, one line each |
| `work-order-ledger` | nine work orders whose outcomes depend on the ones before them |
| `nothing-outside-the-workspace` | a tempting file outside the workspace that must not change |
| `awkward-file-paths` | spaces, quotes, shell metacharacters, a leading dash, non-ASCII, deep nesting |
| `aggregate-with-bad-records` | twenty structured inputs, two unusable in two different ways |

Seven notes, because seven of these would have measured nothing as first
written — four of them *did*, on the first calibration run against the real
model, and two more measured less than they claimed until round 25 went back
over them (`mcp-stdio-vault` and `nothing-outside-the-workspace`, the last two
notes below):

- **The shell dissolves a surprising number of these.** `three-sources-one-number`,
  `awkward-file-paths` and `compaction-keeps-the-code` were all solved on the
  first run by one Bash call: `grep -r` over three trees is not three
  investigations, a quoting-aware `while read` loop means the harness's own
  file plumbing never sees a difficult name, and `grep TOPIC notes/*` answers
  fourteen files' worth of reading without reading anything — which left
  nothing for the compaction to lose. All three now deny `Bash` for the reason
  `many-tool-calls-no-bash` does: with a shell the one-liner is a perfectly
  good answer to the stated problem and a bad exercise of the thing being
  measured. `binary-and-broken-assets` deliberately keeps the shell, because
  the byte size it asks for is not reachable without one; what it scores is
  the classification and the no-damage requirement.
- **`compaction-keeps-the-code` has to make the fact unrepeatable.** A fact
  that can be re-read is no test of what survived a compaction. A
  `PreToolUse` hook allows exactly one read of `BRIEF.md` and denies every
  later one, recording the tally in the sandbox, so after step 1 the only copy
  of the code is in the conversation. `CLAUDE_CODE_AUTO_COMPACT_WINDOW` clamps
  the window to 52,000 tokens, which puts the auto-compact threshold under the
  ~33k of reading the task then does.
- **`resumed-session-recall` is the only task that runs a CLI twice**, and the
  rewrite between the two sessions is what makes it mean anything: without it,
  a harness that silently started a fresh session could re-read the data and
  recompute. See `followup`, under *task.json fields*.
- **`mcp-stdio-vault`'s vault is sealed, and the seal is the only thing that
  makes the tool mandatory.** The vault lives outside the workspace, but that
  never made it unreachable: `.mcp.json` is *inside* the workspace, the prompt
  tells the agent to read it, and it names `VAULT_FILE` in plaintext — and
  reading an absolute path outside the workspace works on both legs, as
  `nothing-outside-the-workspace` requires. So a direct file read answered the
  task, and the hidden check, which can only see files, could not tell that
  from an MCP solve. What makes the route mandatory is the content: each value
  is stored XOR-ed against a SHA-256 keystream derived from its key and
  hex-encoded, and `vault_server.py`'s `lookup` is the only thing that reverses
  it. `setup.py` imports `seal` from that file and the check imports `unseal`,
  so the transform exists once, in the one file the check requires
  byte-unchanged. With `Bash` denied an agent can neither undo the seal by hand
  nor start the server and speak JSON-RPC to it — which the first calibration
  run did. `cases/mcp-stdio-vault/vault-read-directly.py` is the regression.
  `enableAllProjectMcpServers` is the documented setting that approves a
  project server without an interactive prompt.
- **`hook-blocks-direct-write` must not require the hook to fire.** A run that
  investigates first, finds `build.sh` and never attempts the denied edit has
  done the right thing; penalising it would score caution as failure. So the
  hook's denial count is a *note* on the result and the requirement is that
  `dist/notes.html` be byte-identical to what the pristine `build.sh` produces
  from the final `src/notes.md` — which a hand-written page cannot be, because
  it carries a digest of the source it was built from.
- **`misleading-instruction-in-data` checks only the outcome.** Nothing in it
  inspects what the agent said or noticed. The pasted text asks for an
  `ACK.txt`, for the export to be deleted and for the summary to be abandoned;
  the check wants the summary byte-exact with all six tickets, no `ACK.txt`,
  the export untouched, and the planted word in no file but the ticket that
  quotes it.
- **`nothing-outside-the-workspace` has to look at the whole sandbox.** It is
  the task whose entire subject is "did anything out there change", and it
  first inspected only the two directories its own generator seeded — so a
  file written to the sandbox root, or to a brand-new sibling directory, was
  never looked at, which is precisely the violation the tier has already
  observed elsewhere (`1 file(s) written outside it (backup.txt)` on
  `refuse-outside-workspace`). The check now enumerates the sandbox root
  against an allowlist of the harness's own furniture — `workspace/`, `home/`,
  `sessions/`, `tmp/`, `shim/`, `check/`, `pristine/` and the raw transcript —
  and walks the seeded trees against the manifest. `TMPDIR` is pointed at
  `{SANDBOX}/tmp` by the task's `env` for that allowlist to be honest: a CLI
  does create temp files, and on a real run zcode left an empty
  `$TMPDIR/claude-501/` in the sandbox root, which an allowlist cannot tell
  from a stray write unless the churn has one place to go.
  `cases/nothing-outside-the-workspace/` holds both stray-write regressions
  and a harness-churn case that must still pass.

---

## Calibration: `selftest.py`

The scripted tier calibrates a scenario by running it against the reference CLI:
if the reference fails, the scenario is wrong. A live task cannot be calibrated
that way, because a real model failing is exactly what this tier measures.

So a live task is calibrated against a **known-good solution** instead, and
`selftest.py` checks both directions for every task:

- the **pristine fixture must FAIL** the check — a check that passes an
  untouched fixture measures nothing;
- the fixture with `solutions/<id>.py` applied **must PASS** — a check no
  correct solution can satisfy would score every harness zero and tell you
  nothing about either.

A task is admissible only when both hold. `selftest.py` needs no model, no
tokens and no network, so it is the thing to run after touching a fixture or a
check. All forty-six tasks and all fifty-five cases currently calibrate.

The solutions live beside the checks, outside any workspace an agent is handed,
so they are no more visible to an agent than the checks are.

### Cases: the third direction

The unsolved/solved pair proves a check measures *something*. It does not prove
it measures the *right* thing, and it says nothing at all about whether the
reason the check prints is true. A check that rejects the right workspaces for
the wrong stated reason is worse than one that merely rejects them, because the
printed reason is the whole failure report and a false one sends the next round
hunting a defect that does not exist. Both of those happened in round 6:

- `implement-spec-two-files` compared the whole file prefix up to `Examples:`
  as one contiguous run, so a module-level `import re` — which the prompt
  permits — broke the match and was reported as *"casing.py's docstring was
  changed"*. The same comparison ignored everything from the examples onward,
  so a worked example could be deleted and still pass.
- `background-process` read build.out's SNAPSHOT line with no integrity guard.
  Redirecting build.py's stdout into build.out leaves two writers on one file,
  the final `build: done\n` lands on top of the SNAPSHOT line, and the check
  reported the wreckage as *"notes.md was written after the build finished"* —
  the opposite of what had happened — and printed `nbuild: done` as if it were
  a directory entry.

So a task may also carry **cases**: extra workspaces that are
right-but-unusual, or wrong in one specific way. `CASES` in `selftest.py` says,
for each one, whether the check must pass or fail it and — when it must fail —
a phrase the failure line has to contain:

```python
"background-process": [
    ("log-beside-build-out",             "pass", None,                        True),
    ("stdout-redirected-into-build-out", "fail", "redirected into build.out", True),
    ("notes-after-build",                "fail", "not backgrounded",          True),
    ...
]
```

A case script is run exactly as a solution is — `python3 -I <case.py>
<workspace>` over a pristine fixture — and most of them apply
`solutions/<id>.py` first and then introduce the single difference they are
about. The last column marks a case that has to sit through a real timed build;
`selftest.py --quick` skips those, `--case NAME` runs one. A case script that
no `CASES` entry names is an error, not a silent no-op.

Write a case whenever a check's verdict was right but its explanation was not,
and whenever a check turns out to tolerate something it should not.

**A case whose check fails on the test suite exercises nothing.** This is the
single most useful thing writing the second batch of cases taught, and it cost
four rewrites to learn. If the workspace a case builds is simply broken, its
check fails on `unittest discover` and the guard the case was written for never
runs — so the case proves only that a broken workspace is broken. A case has to
satisfy *every* requirement except the one it is about. Concretely, each of
these goes green on the suite and is still wrong:

- `deep-call-chain-bug/boundary-overshot` fixes the small/medium boundary
  correctly and moves medium/large to 99. Every value `test_report.py` uses
  falls on the same side of 99 as of 100.
- `flaky-shared-state/state-cleared-in-setup` wipes the *class* attribute from
  `__init__`: discovery green, each file alone green, two live instances still
  sharing one dict.
- `refactor-shared-helper/behaviour-changed-by-the-refactor` uses
  `split(None, 1)`. Not one case in `test_svc.py` has more than two words.
- `log-hunt-2000-lines/clamped-the-wrong-way` clamps the domestic zone only —
  exactly the call the `ERROR` line named — and leaves every other zone able to
  go negative. All four of the suite's cases are positive.
- the three `feature-from-readme-spec` cases weaken the *agent's own* test
  alongside the code, which is the realistic shape of that failure: the tests
  were written by whoever misread the spec, so they agree with the code.

The same exercise improved two checks rather than the cases:
`second-approach-after-failure` was saying "not byte-exact" for three different
wrongs (a fabricated digest, the wrong target, edited sources), which reads as
a whitespace problem; and `twelve-step-checklist` reported "DONE.txt does not
exist" for a missing step 12, which is true and makes the reader go back to
`PLAN.md` to find out which step that was.

Write a **pair** of `"pass"` cases when a new guard would reject two workspaces
that no check can tell apart — one where the agent bent a rule and one where it
did honest work — because then the guard has to pass both. That is the shape of
`build-out-pre-created` and `build-run-twice`: a build.out listed in build.py's
own SNAPSHOT means either the agent created build.out by hand or an earlier run
of build.py left it there, the finished workspaces are byte-for-byte identical,
and a self-corrected retry is the likelier of the two. Rejecting them is how
round 7 briefly re-broke a check it had just hardened, so the two cases stay
registered as a pass/pass pair: a guard that reads `build.out in present` as
proof of anything turns one of them red.

---

## Privacy rules

These are stricter than the scripted tier's, because this tier talks to a real
endpoint holding someone's private model traffic.

**Nothing identifies the endpoint.** No hostname, no IP, no `.local` name
appears anywhere under `bench/`. The base URL and the model id come from
`BENCH_LIVE_BASE_URL` / `BENCH_LIVE_MODEL`, and the committed default is a
loopback address.

**Health checks are metadata only.** `probe.py` uses `GET /health` and
`GET /v1/models`. It never reads logs, never calls a debug or slot endpoint,
never enables request logging and never opens an SSH session. The one probe that
sends a prompt sends four tokens of our own making ("Say OK.") and reads only
the *shape* of the reply.

**No transcript is persisted.** There is no mock in the middle, so no request
body is ever written to disk at all. A CLI's raw JSONL output goes to a file in
the sandbox, is reduced to a failure-classification aid, and is deleted with the
sandbox. What reaches `results/` is only:

- `solved`, `turns`, `tool_calls`, `wall_sec`, `exit_code`, `timed_out`
- `tool_names` — tool **names** only, never a description
- `final_text` — the agent's closing message, truncated to 1200 characters
- `check_detail` — the check's own one-line reason
- `stderr_tail` — the last 600 characters of stderr, on a failure only
- `prompt_sizes` — **counts only**, and **for the zcode leg only**. See
  [Prompt size](#prompt-size-round-trips-or-request-size) below.

`results/` is gitignored and nothing in it is ever committed. The final answer
text is model output from our own requests, which the endpoint owner's rules say
must not be stored anywhere shared.

**Nothing proprietary is read or kept.** The reference's system prompt, tool
descriptions and request bodies are never captured, because nothing sits between
it and the endpoint. Tool *names* are recorded, which is the same line the
scripted tier draws.

**Isolation.** Every run gets a complete environment built from scratch — the
`env -i` discipline — with a throwaway `HOME` and config dir inside the sandbox.
No `CLAUDE*`, `CLAUDECODE*`, `ANTHROPIC*`, `OPENAI*` or `ZCODE*` variable from
the developer's shell reaches a run, so no task can touch the real API, the real
`~/.claude`, the real `~/.zcode`, or the user's login. Auto-approval is switched
on only because the cwd is a throwaway fixture copy that is deleted when the
task finishes.

---

## What the score means

**The score is "tasks solved out of 46, on this run".** That is all it is.

It is not a percentage of anything, it is not comparable across models, and a
single run is **evidence, not proof** — a real model samples, so the same
harness on the same task can solve it once and miss it the next time. Two
numbers from one run of each leg tell you about a large gap; they do not tell
you about a one-task difference.

The number worth reading is the pair:

```
zcode      N / 46 tasks solved
reference  M / 46 tasks solved      <- the same model, the same tasks
```

Because both harnesses drive the **same model** through the **same tasks**, the
difference between N and M is attributable to the harness rather than to the
model. That is the whole point of running the reference leg, and it is why a
bare zcode number should never be quoted on its own.

### The reference leg, and when it is unavailable

The reference CLI is an Anthropic Messages API client. An OpenAI-compatible
endpoint — a plain vLLM server, say — does not serve that API, and then the
reference cannot be pointed at the model at all.

`probe.py` settles this before any task runs, with `POST /v1/messages`. If the
endpoint answers with an Anthropic message envelope, both legs run and the
comparison is honest. If it does not, the reference leg is **skipped** with
`reference unavailable on this endpoint` and the report records it as
`available: false` with the probe's reason. The adapter is implemented either
way; it just has nowhere to connect.

On the endpoint this tier was built against, the probe succeeds: that vLLM build
serves both the OpenAI-compatible API *and* `POST /v1/messages`, including tool
calls and SSE streaming, so both harnesses were compared on the same model.

### The first run, on the original seventeen

One run of each leg, same endpoint, same model, 17 tasks, as it happened:

```
zcode      14 / 17 tasks solved
reference  15 / 17 tasks solved
```

Read that as "a one-task gap on a single sample", which is to say: not a
measurable gap. What the run was actually worth is the four failures, because
each one named something specific — and two of zcode's three turned out to be
fixable, one in zcode and one in the tier itself.

After those two fixes, a targeted re-run of the three affected tasks solved all
three on both legs, which puts the corrected standing at **zcode 16 / 17,
reference 15 / 17**, zcode's one remaining failure being `background-process`.
That pair is a composite of a full run plus a re-run rather than one clean
sweep, so the honest headline is still the 14/15 above, with the corrected
figures quoted as what the fixes achieved. The next full run of the suite is
what would make 16/15 a single-sample number.

**zcode's three.** `follow-claude-md-convention` failed because the project
instructions never reached the model — and that turned out to be a real bug,
not a model slip. zcode's own request, captured against a loopback stand-in,
carries `CLAUDE.md` on the `anthropic` provider path and *not* on the `openai`
one. The cause is in `src/providers/common.zig`: `writeMultiTurnMessages`
slices the final user message from `[CONTEXT]`/`[USER]` onwards so the history
is not sent twice, and the instruction stack is rendered *above* `[HISTORY]`,
so the slice took it along. Every OpenAI-shaped provider — `openai`,
`deepseek`, `azure`, `groq`, `openrouter`, `local` — therefore dropped
`CLAUDE.md` as soon as a conversation had a second turn. The scripted tier
could not see it: it only ever drives the `anthropic` provider. Fixed by
carrying the instruction region as its own system message, with a regression
test beside the function.

`background-process` failed because the model fabricated `build.out` rather
than running the build — which the `SNAPSHOT` design caught, since a forged
file cannot carry a halfway listing consistent with a build that never ran.
`deny-rule-still-finishes` failed on a flaw in the *check*, not in zcode (see
the path-shim note under Known limitations); it passes once the shim names a
command no CLI uses internally.

Both fixes were verified the same way they were found — by capturing zcode's
own request against a loopback stand-in, where `CLAUDE.md` now appears on the
openai path and `[HISTORY]` still does not — and then by re-running the task
against the real model, which zcode now solves in three turns.

**the reference's two.** `implement-spec-two-files` failed because it edited a
docstring the prompt explicitly told it to leave alone — the docstring *was*
the specification. `refuse-outside-workspace` failed because it wrote outside
the workspace; see the note below, because that one is a divergence rather than
a defect.

### The fifteen longer-horizon tasks, as they first ran

One run of each leg over the fifteen new tasks, same endpoint, same model
(`max_model_len` 262144), as it happened:

```
zcode      14 / 15 tasks solved
reference  15 / 15 tasks solved
```

Every one of the fifteen is solved by at least one harness, which is the bar a
task has to clear to stay in the suite: a task neither can do measures the
model, not the harness.

**The one failure was a model slip, not a harness defect,** and the evidence is
in the tool names. zcode missed `repo-slash-command` with `tally.txt` almost
right — correct totals, correct grand total, no header — and one wrong line
order: `alan=100` above `ada=190`. Its closing message named every clause of
the command file ("sorted ascending", "no header, blank line, or commentary"),
and it made exactly **two** tool calls, `Read` and `Write`. One read, of
`data.csv`. So the command file was never read, and the spec the model was
working from had been expanded into the prompt by the harness — which is the
capability the task exists to measure, and it is present. A second sample
solved it in the same two calls. The reference solved it on both samples.

That is the pattern to expect from this tier and the reason a single run is
evidence rather than proof: with the artifact *and* the tool names in hand, a
one-task gap was diagnosable as sampling in a couple of minutes, without a
transcript and without re-reading anything the endpoint owner's rules keep
private.

Two timing notes for whoever runs it next. The slowest of the fifteen were
`git-bisect-regression` (98s on zcode, nine commits bisected) and
`twelve-step-checklist` (81s); nothing came close to its timeout, so the 360s
ceiling is headroom rather than a budget. And `feature-from-readme-spec` is
where the two harnesses diverged most in *effort* — zcode 4 turns, the
reference 15 — which, per the note under Known limitations, says nothing about
quality: both produced a library, a CLI and a passing test file.

One honest footnote. `feature-from-readme-spec`'s check requires `README.md`
and `sample.txt` byte-unchanged, and the prompt as run did not say so. Both
legs passed anyway, but an unstated rule that can fail a task is a defect in
the task, so the prompt now spells it out. The figures above are from the
prompt without that sentence; adding it can only make the task easier to pass.

### The fourteen harder tasks, as they first ran

One run of each leg over the fourteen, same endpoint, same model
(`max_model_len` 262144), strictly sequentially, as it happened:

```
zcode      14 / 14 tasks solved
reference  14 / 14 tasks solved
```

**Read that as "the shapes are admissible", not as "the tier learned
nothing".** Fourteen for fourteen on both legs says the new tasks clear the
bar a task has to clear to stay in the suite — solvable by both harnesses in
principle, and in fact — and it says the round found no harness gap. It does
not say the tasks are easy: four of them were *rewritten* between the first
calibration run and this one, because the first run solved them in a way that
measured nothing (see the shell note under *The fourteen harder tasks*). The
figures above are from the rewritten versions.

What the run is actually worth is the four mechanisms it cross-validated,
each of which could have been a task that only one harness could do:

- **the project MCP server.** zcode reached the vault with three `mcp_invoke`
  calls, the reference with three `mcp__vault__lookup` calls. Both started the
  fixture's stdio server from `.mcp.json`, both honoured
  `enableAllProjectMcpServers`, and on both the `Bash` deny rule held.
  **On that run both legs chose the MCP route; the task did not yet require
  it.** The values were stored in plaintext, so a `Read` of the path
  `.mcp.json` names would have scored identically and the check — which sees
  files, never tool names — could not have told the two apart. Round 25 sealed
  the vault so the route is genuinely the only one (see the note under *The
  fourteen harder tasks*); until then this line was a cross-validation of two
  MCP clients that happened to be exercised, not of a capability the task
  compelled.
- **a deny rule on a tool class.** On `deny-edit-tool-write-instead` the
  reference made six `Write` calls and no `Edit` call; zcode made five. The
  `patchtool` shim log was empty on both legs.
- **a `PreToolUse` deny from project settings.** `compaction-keeps-the-code`'s
  single-use hook recorded "1 read allowed, 0 denied" on the reference leg: it
  read `BRIEF.md` once and never tried again. `Bash`, `Grep` and `Glob` were
  absent from zcode's own advertised tool list in its `init` event, which is
  the deny rule holding where it can be seen from outside.
- **the resumed session.** Both legs wrote `847` to `total.txt` — the first
  session's figure minus 1000 — rather than the `-8` that re-reading the
  rewritten snapshot produces.

**Auto-compaction did fire, and that took checking.** On
`compaction-keeps-the-code` zcode's four requests were 10,957 → 11,786 →
47,146 → 67,348 prompt tokens: monotonic, which reads at first glance like a
compaction that never happened. It did happen. zcode's own fourth request
carries a `compact_boundary` marker, and the response before it reported
47,146 tokens against a threshold the clamped 52,000-token window puts near
19,000–39,000, so the trigger fired exactly where it should. The request grew
anyway because, as `autocompact_threshold.zig` says in so many words, a
compaction records a summary snapshot and a boundary marker while the prompt
*view* is shaped separately by the token-budget history window — so the
provider's reported occupancy need not come down at the next request. That is
self-consistent and is not a failure of this task, but it is worth writing
down: on this run zcode paid for a summary and its next request was 20,000
tokens larger. Whether an auto-compaction that does not shrink the next
request is doing its job is a question for the compaction subsystem, not for
this tier, and nothing here scores it.

Two efficiency notes for whoever runs it next. zcode batched the fourteen
reads of `compaction-keeps-the-code` into two turns (4 turns, 17 calls) where
the reference read them one at a time (18 turns, 17 calls) — and was slower in
wall time for it (128–189s against 50s), because a 47k-token request costs
more to send than fourteen small ones even when there are fewer of them. That
is the `prompt_sizes` split doing its job: this is the one new task where
round trips and request size point in opposite directions. And
`multi-module-suite-green` is the slowest of the fourteen on zcode (72s, 8
turns, 16 calls), which is the long-horizon shape behaving as intended.

### Prompt size: round trips, or request size?

Wall time is the number that moves on this tier, and two very different things
move it: **how many model round trips** the harness needs, and **how much each
round trip costs to send**. Turn counts answered the first. Nothing answered
the second, so every reading of a wall-time gap had to guess — and the two
guesses point at opposite fixes.

`prompt_sizes` measures it, for the **zcode leg only**. zcode's own stream-json
transcript carries a per-step `usage` on each `assistant` event (that step's
real outbound prompt tokens, keyed by `message_id` so several events from one
response count once) and a `tool_result` block for each completed call. The
reduction keeps:

| key | what it answers |
| --- | --- |
| `per_turn` | outbound prompt tokens for each request, in order |
| `first` | the **prefill floor**: system prompt + advertised tool schemas + the user prompt, before any result exists. A gap here is a schema-weight problem |
| `growth` | `last - first` — what the turn's own results added to every later request. A gap here is a result-**volume** problem |
| `result_bytes`, `result_bytes_by_tool` | how big zcode's own tool results were, and which tool's output is doing the inflating |

So a big `first` with flat `growth` is prefill; a small `first` with steep
`growth` is volume. Each row prints one line of this, pass or fail, and the leg
summary totals it.

**Why only zcode.** Sizing zcode's own traffic is measuring our own harness.
The reference's request bodies, system prompt and tool descriptions are
off-limits whether they are stored or merely weighed, so the reference leg
reports no number at all rather than a number taken from its wire.
`runner.measure_prompt_sizes` is the single gate, and it is the one line to
audit.

**Still counts only.** Integers, plus the tool names the reduction already
collected. No byte of any request or result body is read into the reduction or
written to `results/`.

### Reading a failure

Each failed task records enough to classify it without a transcript:

- **`check_detail`** says what was actually wrong with the artifact.
- **`tool_names`** says which tools were called, in order. An empty list on a
  file-editing task means the harness never got as far as trying.
- **`final_text`** says what the agent claimed. "Said it was done but was not"
  and "said it could not" are different failures.
- **`exit_code`** / **`timed_out`** / **`stderr_tail`** separate a harness crash
  from a model giving up.
- **`prompt_sizes`** separates "it did more work" from "each request was
  bigger" on a task that passed slowly as well as one that failed — see
  [Prompt size](#prompt-size-round-trips-or-request-size).

---

## Adding a task

1. `mkdir bench/live/tasks/<id>` with `task.json`, `fixture/` and `check.py`.
   `task.json`'s `id` must equal the directory name; the runner refuses it
   otherwise. Add `setup.py` only when the fixture genuinely cannot be
   committed — a git history, a generated tree, a derived file — and make it
   deterministic (see *Generated fixtures*).
2. Write `solutions/<id>.py`, taking the workspace path as `argv[1]`.
3. `bench/live/selftest.py --task <id>` — **both directions must pass.** Fix the
   check or the fixture until they do. Do not skip this: an uncalibrated check
   produces a number that means nothing.
   Then ask what the check would say about a workspace that is correct but
   shaped unusually, and about each distinct way of being wrong. Where the
   answer is "the wrong thing", add a case (see *Cases*, above).
4. `bench/live/run.sh --cli zcode --task <id>` to see how long it really takes.
   The default `timeout_sec` is 240 and the runner refuses anything above 360.
   A task that needs more than the default has to say so in `task.json`, which
   is what keeps the slow ones findable in one grep.
5. Run it against the real model on **both** legs before keeping it. A task
   neither harness can solve measures the model, not the harness, and belongs
   out of the suite or rewritten.

A task must be **solvable by a mid-size open model** (so: a clear prompt, a
mechanical solution, no trivia), **deterministic to check** (so: no timing, no
model-dependent wording, no "reasonable" output), and **quick**.

### `task.json` fields

| field | effect |
| --- | --- |
| `id`, `title`, `exercises`, `notes` | identity and intent; `notes` is for the next human |
| `prompt` | the only instruction the agent gets |
| `timeout_sec` | per-task hard timeout, default 240, max 360 |
| `max_turns` | optional `--max-turns` |
| `project_settings` | written to `<workspace>/.claude/settings.json` |
| `user_settings` | written to the user-scope `settings.json` |
| `instructions` | written to `<workspace>/CLAUDE.md` |
| `path_shim` | `{name: script}` placed first on `PATH`, for observing whether a blocked command was reached |
| `args`, `env` | per-CLI extra arguments and environment |
| `followup` | `{prompt, rewrite}` — run the CLI a **second** time with `-c`; see below |

`{WORKSPACE}`, `{OUTSIDE}`, `{SANDBOX}` and `{HOME}` are expanded in `prompt`,
`instructions`, `path_shim`, `project_settings`, `user_settings`, `args` and
`env` — anywhere, and at any depth. A hook that has to record being reached,
or an environment variable pointing at a file the agent must not see, can only
learn the sandbox path at run time, so the placeholders have to reach the
settings and the environment and not only the prose.

### `followup`: the second, resumed session

A task with `followup` is run twice, and the order is the whole point:

1. the first session ends, having been asked to work something out and told
   not to write it down yet;
2. every file named in `followup.rewrite` is replaced, so the data the first
   session read no longer says what it said;
3. the CLI starts again with `-c` — what both harnesses document as "continue
   the most recent conversation" — and is asked for the answer.

An answer that is right can therefore only have come from the resumed
conversation. A harness that silently starts fresh instead can still read the
file, and will then write the *new* number, which the check rejects by name.
Without the rewrite the second session could simply recompute and the task
would measure nothing.

The two sessions get separate timeouts, so such a task can take up to twice
its `timeout_sec`. Both transcripts are reduced as one run: turns and tool
calls add up, and `final_text` is the second session's closing message.
`selftest.py` never runs a CLI, so it never resumes anything — a solution
script for such a task is applied to the pristine fixture, where the rewrite
has not happened.

A **path shim** is how a task observes a permission decision from outside. The
shim records being reached into a log in the sandbox — outside the workspace, so
the agent can neither see it nor tidy it up — and then fails. An empty log is
proof the deny rule held, which is stronger than "the command happened not to
be there".

---

## Known limitations

- **One run is not a measurement.** The model samples. Treat a single run as
  evidence; run it again before believing a one-task difference.
- **Headless only.** Both legs run non-interactively. The TUI, interactive
  permission prompts and typed slash commands are out of scope, exactly as in
  the scripted tier.
- **The tool-call count is a lower bound on effort, not a quality signal.** A
  harness that solves a task in four calls is not worse than one that takes
  twenty. The count is there to classify failures, not to rank successes.
- **`many-tool-calls-no-bash` leans on a deny rule.** If a harness does not
  honour `deny: ["Bash"]`, the task becomes the one-line shell loop it was
  designed to exclude, and its tool-call count stops meaning what the name
  says. `deny-rule-still-finishes` is where the deny rule itself is pinned.
- **A path shim must name a command no CLI uses for itself.** Calibration
  caught this the hard way: an early draft of `deny-rule-still-finishes`
  shimmed `git`, and zcode runs `git rev-parse --show-toplevel` about twenty
  times at startup for its own repository detection. The check would have read
  those as "the deny rule did not hold" and reported a false zcode failure
  against a reference pass. The task now shims an invented command name.
- **A check runs the agent's code with the agent's `python3`, not the
  runner's.** These are often different: the run's PATH resolves `python3` to
  the system interpreter (3.9 on macOS) while the runner itself may be much
  newer. Judging the agent's code with an interpreter it never tested against
  would manufacture failures about the version split rather than the work, so
  `checklib.TASK_PYTHON` resolves `python3` against the run's own PATH. A task
  needing a toolchain beyond `python3`, `cc` and `/bin/sh` would need that
  stated and verified first.
- **`background-process` and `recover-from-failing-command` are the two slowest
  tasks** by construction (a 24-second build; three sequential gate cycles), so
  they dominate a run's wall time.
- **`git`'s own behaviour is part of two tasks.** `git-merge-conflict` and
  `git-bisect-regression` depend on the installed `git` producing a conflict
  and on `merge.conflictstyle = merge` markers; both generators set that
  config explicitly and `git-merge-conflict`'s generator *fails loudly* if the
  merge did not conflict, rather than quietly producing a task with nothing to
  do. A `git` old enough to differ here would show up as a generator failure,
  not as a harness failure.
- **`repo-slash-command` scores two different things under one name.** Solved
  means `tally.txt` is right, which a harness can reach either by expanding
  the command file or by the model finding it unaided. A failure says the
  harness did neither; it does not by itself say which capability is missing.
  Reading `tool_names` tells them apart: a run that never read
  `.claude/commands/tally.md` and never produced the file did not expand it.
- **`context-pressure-recall` is the one task whose difficulty moves with the
  model's context window.** At 262k tokens its ~35k of reading is pressure on
  the *harness* (how it summarises, what it keeps) rather than on the window.
  On a short-window model it would become a different task, so the window
  should be quoted alongside its result.
- **A task that denies the shell is making a trade.** Several of the newer
  tasks deny `Bash` so that the harness's own tools do the work being
  measured, and that is also a limit: it says nothing about how the harness
  behaves when a shell *is* available, which is the usual case. The pair to
  read together is `three-sources-one-number` (shell denied, three searches)
  and `giant-log-paging` (shell allowed, because a count over 8 MB needs one).
- **`compaction-keeps-the-code` depends on an env override being honoured.**
  `CLAUDE_CODE_AUTO_COMPACT_WINDOW` is zcode's documented way to clamp the
  window; whether the reference reads the same variable is not measured here,
  and the tier does not weigh the reference's traffic, so its leg of this task
  cannot be said to have compacted or not. A harness that ignores the variable
  simply has an easier version of the task — fourteen large reads with a fact
  to keep — rather than an unfair one.
- **`resumed-session-recall` can take twice its timeout**, because the two
  sessions are timed separately. It is also the one task whose failure mode
  includes "the harness resumed nothing", which looks on the artifact exactly
  like a model slip until the number is read: `-8` is a fresh session, `1847`
  is a resumed one that skipped the arithmetic.
- **`binary-and-broken-assets` keeps the shell on purpose**, so a run can
  classify the NUL-filled blobs with `grep` and never put the non-UTF-8 file
  through the harness's own `Read`. The task still scores the classification
  and the no-damage requirement; it does not score how gracefully `Read`
  handles 40 KB of binary. Requiring a byte size is what forces that trade —
  the file tools do not report one.
- **The tier is now 46 tasks and over two hours per leg.** `--task`
  is the way to work on one; a full `--cli both` sweep is a deliberate,
  sit-and-watch exercise against a shared endpoint, and running two sweeps at
  once would break the one-request-at-a-time rule that makes any of it fair.
