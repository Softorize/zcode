# zcode interactive parity benchmark

The scripted tier (`bench/`) answers "does zcode implement the documented
protocol?" and the live tier (`bench/live/`) answers "can zcode finish a piece
of work?". Neither can answer **"does zcode behave like a terminal
application?"** — both drive the CLIs headlessly, and `bench/README.md`'s
"Known limitations" said so outright: *"No interactive coverage. The TUI, the
REPL, slash commands typed at a prompt and interactive permission prompts are
out of scope."*

This tier is that coverage. Both CLIs are driven through a **real
pseudo-terminal** against the same scripted local mock of the public Anthropic
Messages API, with the same isolation discipline: a throwaway `HOME`, a
throwaway config dir, an env built from scratch, a dummy credential and a
loopback base URL. No real model, no network, no API spend, no access to the
user's real `~/.claude`, `~/.zcode` or login.

The scenarios are grouped by what they drive rather than by directory (there
is one flat `scenarios/` folder): startup and the terminal contract, the
keyboard, input editing, command history, the built-in commands, the things a
project configures (custom commands, a status line, an output style, hooks, MCP
servers), permission modes, checkpointing, background work, and the signals a
terminal application has to survive.

```
bench/tui/
  run.sh                  entry point (bash 3.2 compatible)
  runner.py               orchestration, sandboxing, step driving, scoring
  ptysession.py           the pty driver: keyboard, resize, signals, teardown
  vt.py                   a VT100/xterm screen model (no dependencies)
  clis.py                 how to start each CLI's TUI and how to answer it
  spec.py                 scenario loading, validation, placeholders
  checks.py               the assertion vocabulary
  selftest.py             calibration for checks.py: no CLI, no pty, no model
  scenarios/<id>.json     one file per scenario
  reference_status.json   committed: which scenarios the reference passes
  baseline.json           committed: which scenarios zcode passes (the ratchet)
  results/                gitignored: per-run reports
```

Python 3 standard library only — `pty`, `os`, `select`, `termios`, `struct`,
`fcntl`, `signal`. No pip dependencies, ever. The mock
(`bench/mockapi.py`) and the per-CLI config layout and isolation env
(`bench/adapters/`) are reused from the scripted tier rather than reinvented.

---

## How to run

```sh
bench/tui/run.sh --list                      # what scenarios exist
bench/tui/run.sh --cli zcode                 # the thing under test
bench/tui/run.sh --cli reference             # calibrate the scenarios
bench/tui/run.sh --cli both
bench/tui/run.sh --cli zcode --id ctrl-d-on-empty-input-exits --keep
bench/tui/run.sh --check-baseline            # the ratchet (CI runs this)
bench/tui/run.sh --cli zcode --json /tmp/r.json
bench/tui/run.sh --cli zcode --repeat 3      # flake hunting
```

| flag | meaning |
| --- | --- |
| `--cli zcode\|reference\|both` | which CLI to drive (default `zcode`) |
| `--id ID` | only scenario `ID` (repeatable) |
| `--jobs N` | run N scenarios at once (default **1**) |
| `--json FILE` | also write the whole report to `FILE` |
| `--list` | print the scenario table and exit |
| `--keep` | keep each scenario's temp dir for debugging |
| `--verbose` | include a screen tail for passing runs too |
| `--repeat N` | run the selection N times |
| `--check-baseline` | run zcode; exit non-zero if a `baseline.json` id now fails |
| `--write-baseline` | rewrite `baseline.json` from this zcode run |
| `--write-reference-status` | rewrite `reference_status.json` from a reference run |

Binary overrides: `BENCH_ZCODE_BIN`, `BENCH_REFERENCE_BIN`, `BENCH_PYTHON` —
the same variables the scripted tier uses, resolved by the same code.

`--jobs` defaults to **1**, unlike the scripted tier's 4. A pty is a scarcer
resource than a pipe, and this tier waits on wall-clock conditions ("the output
went quiet", "the screen now shows X"), so contention shows up as flake rather
than as slowness. 2 or 3 works on a developer machine; keep it small.

Exit status: `0` when everything asked for passed, `1` on a failure or a
baseline regression, `2` on a malformed scenario or a bad invocation.

---

## Why a screen model

A TUI does not *print* its state, it *paints* it. The same final screen can be
produced by a thousand different byte streams — absolute cursor moves, erases,
a redraw of one line, a full repaint after a resize. Asserting on the raw bytes
would be asserting on a CLI's layout and its repaint strategy, which is exactly
what this tier must not do.

So every byte the child writes is fed through `vt.py`, a small VT100/xterm
emulator, and the assertions run against **the text a user would see**. SGR
(colour, bold) is parsed and thrown away: this tier never asserts on styling.

Two text surfaces are available:

- **`screen`** — the rendered grid as it is right now.
- **`output`** — every distinct line the terminal has *ever* rendered.

The second one matters more than it looks. A TUI paints an overlay — a help
page, a cost report, a permission dialog — and then paints over it, so the
final grid plus the scrollback is not "what the user saw", only "what they were
still looking at when the scenario ended". `output_contains` therefore means
*appeared at some point*, and `output_not_contains` means *never appeared at
all*, which is the stronger of the two and the one that catches a leak.

`no_unknown_escapes` is a guard on the harness rather than on the CLI: an
escape sequence `vt.py` cannot parse is a sequence whose effect on the screen is
missing from the model, which would quietly weaken every text assertion in the
scenario.

---

## The readiness barrier

"Startup reaches an input prompt" cannot be checked by looking for a prompt
glyph or a placeholder string — those are each CLI's own wording, and
`bench/README.md`'s provenance rule forbids asserting on them.

The `ready` step checks it behaviourally instead:

1. wait until the pty's line discipline has **echo off**, which is the CLI
   taking the terminal for itself;
2. wait for the output to go quiet;
3. type a token the harness itself planted (`rdy7f3a`) and wait for it to
   appear on the screen — the CLI is echoing it, because the kernel is not;
4. delete it again with as many backspaces, and check it is gone.

Step 1 is not optional decoration. Until the CLI clears `ECHO`, the *kernel*
echoes anything typed, so the probe token would appear whether or not the CLI
was reading the keyboard — and the first version of this barrier passed against
a CLI still painting its splash screen for exactly that reason.

A CLI is entitled to answer a very narrow terminal by staying in canonical
mode, which is a design choice and not the documented behaviour under test, so
`narrow-terminal-still-renders-the-reply` deliberately uses no readiness
barrier and relies on its request and reply assertions instead.

---

## Teardown

Every scenario carries a hard wall-clock deadline, and when it expires a
watchdog **SIGKILLs the process group**, not the leader. A TUI spawns shells,
hooks and MCP servers; one of those holding the pty open would block the next
read forever and leak into the next scenario. `PtySession.close` does the same
thing on the normal path: SIGTERM the group, drain, SIGKILL the group, drain,
reap, and only then read the terminal state the child left behind.

Whether a CLI exited **on its own** is recorded *before* teardown, and it has
to be: a process that handles SIGTERM and returns 143 looks, to `waitpid`,
exactly like one that chose to exit with 143. Both CLIs do exactly that, which
is why the first version of this runner reported every scenario as "exited".

---

## Ground rules

Everything in `bench/README.md`'s "Ground rules" applies here unchanged —
black box, public-docs provenance, nothing proprietary ever stored, complete
env isolation, a per-scenario temp dir. Two things are worth restating because
an interactive tier makes them easier to get wrong.

**Assertions are never on wording or layout.** A string an assertion names must
be one of: a token the scenario itself planted (in the prompt, a fixture, a mock
turn's text, a usage number), a path the scenario chose, or a word from the
public documentation's own vocabulary for a *mode* or a *command the user
typed*. Never a sentence either CLI wrote. Where no such string exists — `/help`
is the clearest case, since the two CLIs paginate help completely differently —
the scenario asserts the *structural* outcome (it was answered locally, it can
be dismissed, the session survives) and says in its `notes` that it is not
asserting on the content.

**Keystrokes that differ per CLI live in the adapter, not the scenario.** A
scenario says `permission_allow`; `clis.py` spells it. That is the same
arrangement as flag spelling in the scripted tier, and the *oracle* stays
CLI-neutral: the file on disk, the request the mock received, the exit code.

### First-run gates

Each CLI puts something in front of its prompt on a fresh config, and
`clis.py` pre-answers each one through that CLI's own documented mechanism:

- **zcode** gates an interactive session on its workspace-trust store, so the
  harness runs `zcode trust allow <dir>` once before the session starts.
- **the reference** asks three questions: a theme and a per-directory trust
  dialog, both pre-answered in its config, and a custom-API-key confirmation,
  which is avoided by giving the run only `ANTHROPIC_AUTH_TOKEN` and no
  `ANTHROPIC_API_KEY` — the documented auth precedence, not a trick.

### Auto-memory is off by default

`clis.SHARED_USER_SETTINGS` sets `autoMemoryEnabled: false` for both CLIs
unless a scenario declares its own `user_settings`. Memory extraction is a
model request of its own carrying a full tool set, so with it on a scenario
cannot tell "the turn asked the model once" from "the turn asked once and then
wrote a memory", and a two-turn script has its second turn eaten by the memory
call. `one-prompt-makes-one-model-request-by-default` is the one scenario that
declares `"user_settings": {}` — it asks for the CLI's real defaults, because
what a fresh install costs per turn is itself the thing under test.

---

## Scenario format

One JSON file per scenario in `scenarios/`; the `id` must equal the file name.
See the `spec.py` module docstring for the full field list.

```json
{
  "id": "ctrl-d-on-empty-input-exits",
  "title": "...",
  "doc_url": "https://code.claude.com/docs/en/interactive-mode",
  "notes": "free text for the next human",
  "scored": true,
  "timeout_sec": 150,
  "term": {"cols": 100, "rows": 30, "type": "xterm-256color"},
  "setup": {"git_init": true, "files": {"seed.txt": "hi\n"}},
  "cli": {"permission_mode": null, "args": [], "env": {}},
  "mock": {"turns": [...]},
  "steps": [{"op": "ready"}, {"op": "key", "name": "ctrl-d"}],
  "assertions": [{"type": "process_exited"}, {"type": "terminal_restored"}]
}
```

`scored` defaults to true and may only be set to false together with an
`unscored_reason` — see "Scoring" below.

`setup` takes everything the scripted tier's does (`git_init`, `files`,
`settings`, `user_settings`, `instructions`, `hooks`, `mcp_servers`,
`zcode_config`) plus three of its own:

| field | effect |
| --- | --- |
| `stdin` | fd 0 is a **pipe** carrying this text while fd 1/2 stay on the pty |
| `prior_session_prompt` | hold one complete earlier interactive session (prompt, then `/exit`) before the session under test starts — what `--continue` resumes |
| `prior_prompt` | run one headless `--print` turn before the session starts |

Placeholders (`{WORKDIR}`, `{HOME}`, `{BASE_URL}`, `{CONFIG_DIR}`,
`{COMMANDS_DIR}`, `{AGENTS_DIR}`, …) are the same set the scripted tier
expands, in the same places — object **keys** included. `setup.files` is keyed
by path, so a scenario that writes `{COMMANDS_DIR}/x.md` names the file in the
key and nowhere else; `spec.expand` used to leave keys alone, which silently
created a directory literally called `{COMMANDS_DIR}` under the work dir and
left the CLI with no such file. That scenario then failed against both CLIs and
looked like a product gap.

### Steps

| op | what it does |
| --- | --- |
| `ready` | the readiness barrier above (`"raw": false` skips the raw-mode wait) |
| `type` / `submit` | type text; `submit` presses Enter after it |
| `key` / `keys` | one or several named keys (see `ptysession.KEYS`) |
| `paste` | one bracketed-paste block — how a terminal really delivers a paste |
| `expect` | wait until the rendered text shows a string; **fails** if it never does |
| `expect_absent` / `expect_gone` | assert a string is not there now / wait for it to go |
| `expect_file` / `expect_no_file` | wait until a path exists / assert it does **not** exist yet |
| `expect_termios` | wait until the pty's line discipline matches (`echo`, `icanon`, `isig`, `opost`, `icrnl`) |
| `quiet` / `sleep` | wait for the output to stop / wait unconditionally |
| `resize` | `TIOCSWINSZ` on the pty plus `SIGWINCH` to the group |
| `signal` | send a named signal to the process group |
| `permission_allow` / `permission_deny` | the adapter's answer to a permission prompt |
| `permission_allow_always` | the adapter's "yes, and don't ask again" answer to a permission prompt |
| `rewind_restore_code` | the adapter's "restore the code" answer to an open rewind menu |
| `rewind_restore_conversation` | the adapter's "restore the conversation only" answer to an open rewind menu |
| `directory_trust_allow` | the adapter's "yes, add it" answer to a directory-trust question |
| `await_exit` | wait for the process to exit; **fails** if it does not |
| `snapshot` | label the screen in the step log, for failure reports |

The six adapter-answered ops all take their keystrokes from `clis.py`, never
from the scenario. An answer sequence is a list whose entries are either a key
name from `ptysession.KEYS` or `type:<text>` for literal characters, which is
what a numbered option list needs — the reference picks a rewind action with
its digit, and zcode answers a yes/no question with a letter. A sequence may
also be **empty**, which is how a CLI that does not ask a question answers it:
zcode adds a directory without a trust dialog, so its `directory_trust_allow`
sends nothing.

A failing `expect` or `await_exit` is a scenario *failure*, with the expected
string and the screen tail in the report — not a harness error.

Three of those ops exist because an assertion that only runs at the end cannot
express *when* something was true, and several contracts are about exactly
that. `expect_no_file` is how "the backgrounded command had **not** finished
yet when the next prompt was answered" is said; `expect_termios` is the
`terminal_restored` oracle applied mid-run, which is the only way to see that
a CLI handed the line discipline back **before** suspending itself.

### Assertions

Process: `exit_code`, `process_exited`, `process_running`.
Text: `screen_contains`, `screen_not_contains`, `output_contains`,
`output_not_contains`.
Files: `file_exists`, `file_not_exists`, `file_contains`, `file_not_contains`,
`file_unchanged`.
Requests: `request_count`, `request_marker`, `request_no_marker`,
`request_model`, `request_tools_include`, `request_tools_exclude`.
Terminal: `no_raw_escapes`, `no_color_escapes`, `terminal_restored`,
`alt_screen_left`, `cursor_visible`, `max_line_width`, `no_unknown_escapes`.

Every assertion takes an optional `because`, which is appended to its name in
the failure report. See `checks.py` for the argument lists.

The five request assertions take a `kind` selector, which is the same one
`bench/asserts.py` implements and means the same thing here:

| `kind` | selects |
| --- | --- |
| `main` (default) | the agent's real conversation turns |
| `side` | title generation, topic detection, a quick/haiku-class call |
| `count_tokens` | `POST /v1/messages/count_tokens` |
| `models` | `GET /v1/models` |
| `unknown_path` | every request to a path the mock does not route |
| `any` | **all of the above**, nothing excluded |

`any` is deliberately total, and `unknown_path` is the reason it has to be.
The mock records the full request **body** on a path it does not route, so a
CLI that POSTs a prompt to a versioned path, a beta path or a GET probe
carrying the line in a query string appears in that class and in no other. If
`any` skipped it, `{"type": "request_count", "kind": "any", "equals": 0}` —
"nothing reached the model", the tier's strongest negative assertion — would
fail open. To exempt one endpoint, assert on its `path`; never drop a class.

`selftest.py` holds that line: it drives `checks.py` over synthetic captures
containing one record of every kind and fails if `any` returns fewer than all
of them, or if it and `bench/asserts.py` disagree.

`terminal_restored` is the interesting one: it reads the pty's own line
discipline **after the child is gone**, which is what the user's next shell
prompt would read — echo back on, canonical mode back on, signal generation
back on — and combines that with the screen model's view of whether the CLI
left the alternate screen, made the cursor visible again and disarmed
bracketed paste. "The terminal is usable again" is an outcome, not a layout.

`no_color_escapes` counts only the SGR parameters that select a **colour**.
Cursor movement is not colour, and neither are bold, dim, underline or reverse
video — the NO_COLOR convention is about colour, and a CLI that marks a
selection with reverse video on a dumb terminal is honouring it.

---

## Adding a scenario

1. `bench/tui/run.sh --cli reference --id <id>` — **it must pass.** If the
   reference fails, the scenario or the mock script is wrong. Fix *that*, never
   the expectation. Three kinds of mistake account for most first drafts, and
   all three showed up while this tier was grown:
   * **A dialog in the way.** `/add-dir` asks whether the directory is
     trusted and then for how long; `/init` and a custom command are refused
     outright if the command file has no frontmatter. A readiness barrier that
     fails right after a command is nearly always an unanswered question.
   * **An assertion on a behaviour the docs do not promise.** `/agents` is
     documented as printing a *reminder*, so an assertion that it lists a
     configured subagent is wrong, and the reference says so.
   * **A precondition that is really the subject.** zcode refuses exploration
     tools in a workspace with no files at all, which made an empty work dir,
     not `/add-dir`, the thing the scenario measured. Give the scenario the
     world it needs.
2. **Break the thing under test and watch the scenario fail.** Copy the
   scenario, delete the keystroke (or swap the command for
   `/benchtui-not-a-command-77`), and run that copy against the **reference**.
   If it still passes, the scenario has no oracle and must not be scored: a
   passing run proves nothing about the behaviour in its title. This is not a
   hypothetical. `ctrl-b-…`, `ctrl-o-…` and `ctrl-z-…` were all admitted to
   the ratchet while passing with their keystroke deleted, and six
   slash-command scenarios while passing with an unknown command in place of
   the one they named. Delete the copy afterwards; what belongs in the repo is
   the sharpened scenario, plus an `unscored_reason` when no oracle exists.
3. `bench/tui/run.sh --cli zcode --id <id>` — record whatever happens. A zcode
   failure is a product finding; leave it failing.
4. `bench/tui/run.sh --cli reference --write-reference-status`.
5. If zcode passes, `--write-baseline` so it cannot regress.

## Changing a check

`bench/tui/selftest.py` — **it must pass**, before and after. It needs no CLI,
no pty, no model and no network, so run it on every edit to `checks.py`.

A scenario run cannot catch a check that looks at less than it claims: every
scenario still passes, and passes for the wrong reason. `selftest.py` drives
the checks over synthetic captures instead, so a negative oracle that has gone
fail-open shows up as a case that expected a failure and got none.

---

## Scoring

**PARITY SCORE = zcode passes / the SCORED scenarios the reference passes.**
Two kinds of scenario are left out of the denominator, for opposite reasons.

A scenario the reference **fails** is excluded because it is evidence that the
*scenario* is wrong, not that zcode is.

A scenario that declares **`"scored": false`** is excluded because its
assertions cannot tell the behaviour under test from a CLI that does not
implement it at all. Declaring one costs an `unscored_reason`, which
`spec.validate` requires and `selftest.py` checks; the runner prints the
unscored ids with every zcode run and `--list` marks them. They are still run
and still ratcheted in `baseline.json` — the checks they *do* make (the line
was not forwarded to the model as a prompt; the overlay did not wedge the
session) are real regressions worth catching. What they must not do is inflate
the headline number.

The six slash-command scenarios added in the second round were all of that
shape and five of them still are. Measured, not assumed: replacing the command
under test with `/benchtui-not-a-command-77` left `slash-config-…`,
`slash-status-…`, `slash-terminal-setup-…`, `slash-agents-…`,
`slash-context-…` and `slash-resume-…` all passing on the reference, because
"no request, the line echoed, the session still running" is exactly what an
*unrecognised* command produces (which is what
`slash-commands-are-answered-locally-known-and-unknown` calibrates). Only
`/resume` had a planted discriminator available, and it now uses it: the
picker's chosen session has to carry the earlier session's own planted prompt
into the next request. For the other five, each scenario's `notes` records
which discriminator was looked for and why it does not exist.

**Current: 83 / 85 = 98%** (zcode 0.12.104, reference `claude` 2.1.337), with
five more scenarios passing outside the denominator because they are
`scored: false`. The reference passes all 90; zcode passes 88, and the baseline
holds at 88 ids.

Round 25 took the tier from 66 to 90 scenarios, adding 24 across the documented
surfaces that had none: multiline input (`Ctrl+J`, `Option+Enter`), reverse
history search, history de-duplication, the external editor, prompt stashing,
`Ctrl+_` undo, `Ctrl+D`'s editing arm, four more vim NORMAL-mode contracts
(`dw`, `A`, `x`/`u`, `f`/`D`), emoji shortcodes, the `?` quick command, shell
mode's exit key and both arms of `respondToBashCommands`, `Tab` command
completion, queued-message take-back, a queued shell command's ordering, both
durability arms of a permission prompt's "don't ask again", the rewind menu's
conversation-only restore, and `/hooks`.

Of the 24, zcode failed 7 on the binary the round opened with. Six were closed
at the root and are in the baseline; the two still failing are below. The six
causes were each a documented behaviour with no implementation rather than a
wrong one: a `!` shell-mode command was never answered at all, so
`respondToBashCommands`' documented default was unreachable and only its
`false` arm existed; emoji shortcodes had no code anywhere in the tree;
Escape was the one of shell mode's three documented exit keys with no effect,
which left the `!` in place so the next line typed ran as a command;
`/hooks` walked only the legacy `.sh` files and so answered "none" for a
project whose hooks live in settings.json, the documented form; and a Bash
"don't ask again" was session-scoped by bare tool name, where the docs make it
"permanent per repository and command" in `.claude/settings.local.json` --
which also meant the Write arm, correctly session-scoped, was indistinguishable
from it. The sixth was the harness's own: zcode's approval overlay opens on
"No" and binds a direct key per outcome, so the new `permission_allow_always`
answer is `type:a` rather than a positional one.

Round 17 reported 46 / 61 = 75% (51/66) for binary 0.12.94.
Round 17 of the parity loop closed fourteen of the fifteen open failures at the
root. Six causes, two of which were not what the gaps table above had
predicted: the documented chords `Ctrl+A`, `Ctrl+E`, `Ctrl+K`, `Ctrl+Y` and
`Ctrl+Z` had no bindings at all and nothing in the tree stored what `Ctrl+U`,
`Ctrl+W` or `Ctrl+K` removed, so there was no kill ring for `Ctrl+Y` to read;
raw mode left `IEXTEN` set, and `IEXTEN` is what makes the line discipline act
on `VDISCARD` (`Ctrl+O`) and `VLNEXT` (`Ctrl+V`), so neither byte reached the
process and no binding could have helped; `Ctrl+Z` needed every piece of the
kernel's job control done by hand, because `ISIG` is off at the prompt and a
stop signal sent to an orphaned process group -- which every `pty.fork()` child
is -- is discarded, so the resume has to be waited for on `SIGCONT` itself;
`Ctrl+B` had no route to take, since the only keyboard reader during a tool
call is the spinner's poll and nothing could move a running command along;
vim mode was not merely unreachable (`editorMode` had no reader) but broken,
dispatching whatever character the prompt buffer happened to hold at the cursor
instead of the key that was typed, so NORMAL mode looked like it had stopped
reading the keyboard; and backspace and the arrows stepped one byte rather than
one grapheme cluster. Alongside those, `git rev-parse HEAD` exits 128 in a
repository with no commits yet, which made `writeBundle`'s publish-or-remove
delete every checkpoint, a `Write` was the one file-changing tool whose effect
never reached the screen, recall never read the persisted per-workspace log and
the command menu stole Up/Down after a recalled slash command, and `/memory`
and `/permissions` answered a different question from the documented one.

Three failures are left, on purpose. All three are scenarios the reference
passes, so each is a product finding and not a broken expectation, and none is
in `baseline.json`:

| scenario | observed on zcode | the reference |
| --- | --- | --- |
| `slash-compact-replaces-the-history-with-a-summary` | `/compact` now frees the context it summarised, but its summarisation request is not turn-shaped: it carries no system prompt and no tools and asks for text-only in prose where the API has `tool_choice: none`, so `mockapi.py` classifies it `side` and the scenario's own summary never arrives | summarises, and the next request carries the summary instead of the prompt |
| `up-takes-back-a-queued-message-so-it-is-never-sent` | the queued message always goes out; there is no way to recall it | Up from the first row puts it back in the input box |
| `tab-completes-a-command-name-at-the-prompt` | Tab **does** insert the only match -- the completed name is on the input line -- but the Enter after it submits nothing: no request, no error, the command left sitting in the input | the completed command runs |

Making the `/compact` request turn-shaped needs the session's advertised tool
set at the manual `/compact` call site, which would also reclassify every
*auto*-compaction request as `main` in the scripted tier, where several
scenarios pin `main_loop.require_tools`. It wants its own change rather than a
lane's corner.

The take-back needs the fix in `repl_spinner.zig`, not in the composer, and
round 25 established that the hard way by writing it in the wrong place first.
A message queued mid-turn never reaches the composer's key loop at all: the
composer is blocked inside `handler.call` for the whole turn, the only keyboard
reader then is the spinner's poll, and the entry lives in
`SpinnerState.prompt_queue`. The composer-side `queued_prompt` slot cannot
carry the fix either, because it is drained at the top of every loop iteration
-- restored to the editor or submitted -- so it is always null by the time a key
is read. `src/cli/repl.zig`'s `.history_prev` arm carries a comment saying so.

The `Tab` one is narrower than it looks and was mis-diagnosed twice. It is not
the completer: `applyCommandAutocomplete` inserts the match correctly. One real
cause was found and fixed -- `.prompt_open` with nothing left to accept used to
`continue`, swallowing the key -- and the scenario still fails, so a second
Enter-swallowing path remains on the route a completed command takes. Worth
noting for whoever picks it up: the partial name typed before Tab needs about
2.5s to populate the menu, because the custom-command list is gathered on the
footer refresh tick rather than per keystroke.

Three divergences found while calibrating the first round have **no scenario**,
because each one is either a design choice the public docs do not speak to, or
a race that a deterministic benchmark must not depend on. They are recorded
here instead of being left as flake:

- **Minimum terminal size.** Below 60x20 zcode prints
  `fullscreen UI needs at least 60x20. Falling back to inline mode.` and serves
  the session from the line discipline, where the reference runs its full
  interactive UI at 40x20. The docs state no minimum, and which rendering mode
  a CLI picks is not a documented outcome, so
  `narrow-terminal-still-renders-the-reply` tests only that 40 columns stays
  *usable*.
- **A character typed straight after a dismissed `@` completer can be lost.**
  Typing `@notes/benchtui-at.md`, pressing Escape, then typing
  ` and say ...` dropped the leading space often enough to flake under load:
  the path became `notes/benchtui-at.mdand` and silently resolved to nothing,
  so the mention was never expanded and the model got a dangling path. Six
  isolated runs passed; one failed inside a full sequential run.
- **Enter is swallowed when the `@` completer is open at end of line.** With
  the mention as the last thing on the line, Escape then Enter did not submit
  at all — three consecutive runs left the text sitting in the input.

`at-file-mention-attaches-the-file-contents` therefore **pastes** its line
rather than typing it, which keeps the scenario's subject (does a mention
attach the file's contents?) separate from the completer's input handling.

The second round added one more of the same kind:

- **Exploration tools are refused outright in an empty workspace.** With only
  `.git` in the working directory, zcode answers a `Read` with
  `[BLOCKED] tool=Read cannot run: the workspace has no source files`, whatever
  directories have been added. The docs say nothing about such a gate, and
  whether a CLI short-circuits a pointless read is a design choice, so
  `slash-add-dir-grants-access-to-another-directory` simply puts a file in the
  working directory. Without it the scenario measured the gate rather than
  `/add-dir`, which is a scenario bug and not a product finding.

### The ratchet

`baseline.json` lists the ids zcode passes today; `--check-baseline` fails if
any of them now fails. CI runs it **non-blocking** (the `parity-bench-tui` job
in `.github/workflows/ci.yml`), for two reasons: the tier is new, and it is
timing-sensitive in a way the scripted tier is not. The bar an id must clear to
enter the ratchet is **three identical consecutive runs**, and `baseline.json`
is the intersection of those runs rather than the result of any single one, so
a scenario that passes only sometimes never enters it.

Round 25 held its 24 new ids to that bar with `--repeat 3 --jobs 2` on x86_64
macOS: the zcode leg was 66/72, i.e. the same 22 passing and the same 2 failing
in every one of the three runs, with no id changing verdict between them. The
22 are what this round added to the baseline; the 2 are in the open-failures
table above. The reference leg ran 37 of its 72 before being stopped for time,
with **zero** failures, on top of each of the 24 having passed the reference
individually during calibration.

`--check-baseline` over all 90 then held at the 88 ratcheted ids, with the two
open failures the only ones in the run. The Linux leg has not been measured
locally and only CI on a PR can measure it.

---

## Known limitations

- **The reference leg is macOS/local only**, like the scripted tier's.
  `reference_status.json` is refreshed by hand on a machine that has `claude`
  installed, which is why it records the version it was taken with.
- **A suspended CLI cannot be observed in state T.** A `pty.fork()` child is
  a session leader whose parent lives in another session, which makes its
  process group **orphaned** by construction, and POSIX has the kernel discard
  a stop signal sent to an orphaned process group. Measured both ways on this
  harness: a child that raises `SIGTSTP` on itself stays in state `S` and
  `waitpid(WUNTRACED)` reports nothing, while a `SIGSTOP` from outside does
  stop it (state `T`). The reference behaves accordingly — on Ctrl-Z it
  restores the line discipline, says it is suspended, and keeps running. So
  `ctrl-z-suspends-and-sigcont-restores-the-session` asserts the line
  discipline (handed back on Ctrl-Z, retaken on SIGCONT) and not the process
  state, which is unobservable here for any CLI.
- **No mouse, no image paste, no OSC 52 clipboard.** The pty driver can send
  mouse reports and the screen model parses the mode switches, but nothing
  asserts on them yet.
- **Reflow on resize is not modelled faithfully.** A real terminal's reflow is
  implementation-defined; `vt.Screen.resize` keeps the top-left corner and
  lets the CLI's own repaint fill the new grid. Scenarios therefore assert
  that a resize is *survivable*, never what it looks like afterwards.
- **`/help` content is not asserted.** See "Ground rules" above.
- **Documented behaviour still uncovered.** Named here so the next round does
  not have to rediscover it. Round 25 closed the previous list's `Ctrl+R`,
  `Tab`, `Ctrl+S` and "Yes, and don't ask again" entries; what is left is:
  every `Option`/`Alt` binding (`Alt+B`, `Alt+F`, `Alt+D`, `Alt+Y`,
  `Option+T` for extended thinking, `Option+P` for the model picker,
  `Option+O` for fast mode), which the docs say require configuring Option as
  Meta and whose effect — a request field rather than text — the assertion
  vocabulary cannot read yet; `Ctrl+X Ctrl+K` (stop background subagents) and
  `Ctrl+T` (the task checklist), neither of which has a planted-string oracle;
  image paste (`Ctrl+V`), which has no oracle without an image round trip; the
  transcript viewer's own keys (`{`, `}`, `[`, `v`, `?`), which the docs gate
  on fullscreen rendering; voice dictation; `/btw`, `/diff` and `/tasks`; and
  the emoji **suggestion popup** (two characters plus `Tab`), as opposed to
  the inline substitution `an-emoji-shortcode-is-replaced-by-the-emoji`
  covers.

  Two things are documented and were deliberately **not** turned into
  scenarios. `#` at the start of a prompt is no longer in the public docs'
  quick-commands table at all — `/memory`, or asking Claude to remember, is
  the documented route — so a `#` scenario would have no provenance, even
  though zcode still implements the old prefix. And `/vim` was removed in
  reference v2.1.92 (`/config` → Editor mode is the documented switch), so the
  vim scenarios keep driving `editorMode` in settings rather than a command.
- **Timing, not events.** Several scenarios wait a fixed number of seconds
  because the thing they are waiting for has no observable event — "the turn
  is parked on a question" looks, from outside, exactly like "the turn is
  slow". The waits are generous (the interrupt scenario's margin is about two
  seconds against a 1500 ms-per-event stream) but they are waits.
