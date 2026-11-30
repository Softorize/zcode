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

**Current score: 210 / 221 = 95%** (zcode 0.12.74, reference `claude` 2.1.333).
Round 1 of the parity loop took this from 70 to 195/197; a completeness pass then
added 24 scenarios for documented behaviour nothing covered, which is why the
denominator moved and the percentage fell — the new scenarios are findings, not
regressions.

Two of the eleven failures are deliberate divergences where zcode fails closed
and the reference does not: `pretooluse-exit2-blocks-bash` (a hook declared in a
project-scope `settings.json` does not run in an untrusted workspace) and
`mcp-project-config-loads` (a project-scope `.mcp.json`'s servers are not spawned
in one). Both need a workspace-trust product decision rather than a fix; see the
0.12.74 section of `CHANGELOG.md`. Do not "fix" either by loosening the check.

The other nine are open gaps, each failing against a reference that passes:

| scenario | zcode today |
| --- | --- |
| `bare-mode-skips-claude-md` | `--bare` still sends the project `CLAUDE.md` |
| `bare-mode-does-not-run-a-user-hook` | `--bare` still runs a user-scope `PreToolUse` hook |
| `disallowed-tools-star-removes-every-tool` | `--disallowedTools "*"` leaves the whole tool set advertised |
| `read-deny-rule-blocks-grep` | a `Read(...)` deny rule does not cover `Grep` on that path |
| `disable-bypass-permissions-mode-refuses-the-mode` | `permissions.disableBypassPermissionsMode` does not stop `--permission-mode bypassPermissions` |
| `bash-output-max-chars-setting-ignores-the-env-var` | `bashOutputMaxChars` does not outrank `BASH_MAX_OUTPUT_LENGTH` |
| `bash-maintain-project-working-dir-env-resets-cwd` | `CLAUDE_BASH_MAINTAIN_PROJECT_WORKING_DIR` is not honoured |
| `api-retry-event-announces-the-retry` | no `system`/`api_retry` event before a retry |
| `plugin-dir-missing-path-reported-not-fatal` | no `plugin_errors` in the `system`/`init` event |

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

> Calibration note: a file-writing tool allowed only by a **project**-scope
> `settings.json` is still refused in a headless run — fail-closed behaviour for
> an untrusted repo. Put allow rules for `Write`/`Edit` in `user_settings`. Deny
> rules are honoured from either scope, and `Bash(<prefix>:*)` allow rules work
> at project scope.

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
{"type": "tool_result", "request_index": 1, "tool_use_id": "toolu_1",
 "is_error": false, "content_contains": "created"}
{"type": "tool_result_absent", "request_index": 1, "tool_use_id": "toolu_1"}
{"type": "no_request_to", "path_contains": "/v1/complete"}
```

`request_marker`'s `where` is `system`, `messages` or `any`: it asks whether a
string **the scenario itself planted** (in `CLAUDE.md`, a fixture, the prompt)
came back in the request — which proves the CLI loaded it without asserting on
anything the model was told.

`tool_result` is the structural tool-protocol check: does the N-th main-loop
request carry a `tool_result` block for that `tool_use` id, with that error flag
and that substring in its content?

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

- **No interactive coverage.** Headless (`--print` / `-p`) only. The TUI, the
  REPL, slash commands typed at a prompt and interactive permission prompts are
  out of scope.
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
