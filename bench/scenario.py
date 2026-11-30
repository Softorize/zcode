#!/usr/bin/env python3
"""Loading, validating and materialising a parity-benchmark scenario.

A scenario is a directory ``bench/scenarios/<category>/<id>/`` holding
``scenario.json`` plus any fixture files it wants copied into the working
directory.  See bench/README.md for the authoring guide; this module is the
normative description of what the fields mean.

scenario.json
-------------
    {
      "id": "write-creates-file",            must equal the directory name
      "category": "tools",                   must equal the parent directory
      "title": "Write creates a new file",
      "doc_url": "https://code.claude.com/docs/en/...",
          the public documentation page the expectation is derived from.
          Required: a scenario with no public source is not admissible.
      "notes": "optional free text for a human reader",

      "model": "claude-sonnet-4-5-20250929",  default; sent as --model
      "timeout_sec": 60,                      hard cap on the CLI (default 60)

      "setup": {
        "git_init": false,                   run `git init` in the workdir
        "files": {"seed.txt": "contents\n"},  files created before the run.
            Keys are paths; relative ones resolve against the working
            directory, and placeholders are expanded, so
            "{PROJECT_SETTINGS_FILE}" or "{CONFIG_DIR}/agents/x.md" work.
            A value may be a string, or an object for a JSON file:
            {"json": {...}} is serialised, {"mode": "0755"} sets the mode,
            {"copy": "fixture.sh"} copies a file from the scenario dir.
        "settings": {"permissions": {"deny": ["Bash(rm:*)"]}},
            written as JSON to the *project* settings file
            (<workdir>/.claude/settings.json), which both CLIs read.
        "user_settings": {...},              same, at user scope
        "instructions": "MARKER-123",        written to the instruction file
            (CLAUDE.md).  Use it with the request_marker assertion to prove
            the CLI actually loaded it.
        "hooks": {...},                      merged into "settings" as the
            settings.json `hooks` object; pair with {"copy": "hook.sh",
            "mode": "0755"} in `files` and the hook_fired assertion.
        "mcp_servers": {"name": {...}},      written to <workdir>/.mcp.json
            as {"mcpServers": {...}}
        "zcode_config": {"key": value}       extra ~/.zcode/config.toml keys
            (zcode adapter only; an escape hatch for a knob with no neutral
            spelling -- prefer `settings`)
      },

      "cli": {
        "mode": "print-json",                print-text | print-json |
                                             print-stream-json
        "prompt": "Create out.txt",          positional prompt, or null
        "stdin": null,                       string piped to stdin
        "permission_mode": null,             --permission-mode value
        "max_turns": null,                   --max-turns value
        "args": ["--add-dir", "{WORKDIR}"],  extra args for both CLIs
        "args_zcode": [],                    extra args for zcode only
        "args_reference": [],                extra args for the reference only
        "env": {"FOO": "1"},                 extra env for both
        "env_zcode": {}, "env_reference": {} per-CLI extra env
      },

      "mock": { ... },                       the mockapi.py script; see the
          module docstring of bench/mockapi.py for the turn vocabulary
      "assertions": [ ... ]                  see bench/asserts.py
    }

PLACEHOLDERS
------------
Any string in ``setup``, ``cli.args*``, ``cli.env*``, ``cli.prompt``,
``cli.stdin`` and in an assertion's ``path`` is expanded with:

    {WORKDIR}   the scenario's working directory (the CLI's cwd)
    {TMPDIR}    the scenario's temp dir
    {HOME}      the throwaway home
    {PORT}      the mock's port
    {BASE_URL}  http://127.0.0.1:{PORT}
    {MODEL}     the scenario's model id
    {ID}        the scenario id

    {CONFIG_DIR}             this CLI's config dir
    {SETTINGS_FILE}          user-scope settings.json
    {PROJECT_SETTINGS_FILE}  project-scope settings.json
    {INSTRUCTIONS_FILE}      CLAUDE.md
    {HOOKS_DIR} {AGENTS_DIR} {SKILLS_DIR} {COMMANDS_DIR} {MCP_CONFIG}

The CLI-specific ones come from the adapter's Layout, which is how one
neutral scenario maps onto each CLI's own config locations.
"""

import json
import os

import asserts

MODES = ("print-text", "print-json", "print-stream-json")
DEFAULT_MODEL = "claude-sonnet-4-5-20250929"
DEFAULT_TIMEOUT = 60


class ScenarioError(Exception):
    pass


def expand(value, mapping):
    """Recursively expand {PLACEHOLDER} tokens in strings, lists and dicts."""
    if isinstance(value, str):
        for name, replacement in mapping.items():
            token = "{%s}" % name
            if token in value:
                value = value.replace(token, str(replacement))
        return value
    if isinstance(value, list):
        return [expand(item, mapping) for item in value]
    if isinstance(value, dict):
        return {expand(k, mapping): expand(v, mapping) for k, v in value.items()}
    return value


class Scenario(object):
    def __init__(self, directory, raw):
        self.directory = directory
        self.raw = raw
        self.id = raw["id"]
        self.category = raw["category"]
        self.title = raw.get("title") or self.id
        self.doc_url = raw.get("doc_url")
        self.model = raw.get("model") or DEFAULT_MODEL
        self.timeout_sec = int(raw.get("timeout_sec") or DEFAULT_TIMEOUT)
        cli = raw.get("cli") or {}
        self.mode = cli.get("mode") or "print-json"
        self.prompt = cli.get("prompt")
        self.stdin = cli.get("stdin")
        self.permission_mode = cli.get("permission_mode")
        self.max_turns = cli.get("max_turns")
        self.cli = cli
        self.mock = raw.get("mock") or {}
        self.assertions = raw.get("assertions") or []
        self._mapping = {}

    # -- placeholder binding ---------------------------------------------
    def bind(self, mapping):
        """Return a copy of this scenario with placeholders resolved."""
        bound = Scenario(self.directory, self.raw)
        bound._mapping = dict(mapping)
        bound.prompt = expand(self.prompt, mapping)
        bound.stdin = expand(self.stdin, mapping)
        bound.assertions = expand(self.assertions, mapping)
        return bound

    def extra_args(self, cli_name):
        args = list(self.cli.get("args") or [])
        args += list(self.cli.get("args_" + cli_name) or [])
        return expand(args, self._mapping)

    def env_overrides(self, cli_name):
        env = dict(self.cli.get("env") or {})
        env.update(self.cli.get("env_" + cli_name) or {})
        return {str(k): str(v) for k, v in expand(env, self._mapping).items()}

    def setup(self):
        return expand(self.raw.get("setup") or {}, self._mapping)

    def mock_script(self):
        """The script handed to mockapi.py, with placeholders expanded."""
        spec = expand(self.mock, self._mapping)
        return {
            "main_loop": spec.get("main_loop") or {},
            "turns": spec.get("turns") or [],
            "fallback": spec.get("fallback"),
            "side": spec.get("side"),
        }


def validate(directory, raw):
    """Return a list of problems with a scenario (empty when it is well-formed)."""
    problems = []

    def need(field):
        if not raw.get(field):
            problems.append("missing required field %r" % field)

    for field in ("id", "category", "title", "doc_url"):
        need(field)

    expected_id = os.path.basename(directory.rstrip("/"))
    expected_category = os.path.basename(os.path.dirname(directory.rstrip("/")))
    if raw.get("id") and raw["id"] != expected_id:
        problems.append("id %r does not match its directory %r" % (raw["id"], expected_id))
    if raw.get("category") and raw["category"] != expected_category:
        problems.append(
            "category %r does not match its parent directory %r"
            % (raw["category"], expected_category)
        )

    url = raw.get("doc_url") or ""
    if url and not url.startswith("http"):
        problems.append("doc_url must be a public URL, got %r" % url)

    cli = raw.get("cli") or {}
    if cli.get("mode", "print-json") not in MODES:
        problems.append("cli.mode %r is not one of %r" % (cli.get("mode"), MODES))
    if cli.get("prompt") is None and cli.get("stdin") is None:
        problems.append("cli needs a prompt or stdin; both are null")

    mock = raw.get("mock") or {}
    if not mock.get("turns"):
        problems.append("mock.turns is empty -- a scenario must script the API")
    for position, turn in enumerate(mock.get("turns") or []):
        kind = turn.get("type", "assistant")
        if kind not in ("assistant", "http_error", "disconnect", "slow",
                        "overloaded", "rate_limit"):
            problems.append("mock.turns[%d]: unknown type %r" % (position, kind))
        if kind == "assistant" and not (turn.get("text") or turn.get("tool_use")
                                        or turn.get("thinking")):
            problems.append("mock.turns[%d]: an assistant turn with no content" % position)
        for call in turn.get("tool_use") or []:
            if not call.get("name"):
                problems.append("mock.turns[%d]: a tool_use with no name" % position)
            if not call.get("id"):
                problems.append(
                    "mock.turns[%d]: a tool_use with no id -- scenarios pin ids so "
                    "the tool_result assertion can name one" % position
                )

    if not raw.get("assertions"):
        problems.append("assertions is empty -- the scenario would prove nothing")
    problems += asserts.validate(raw.get("assertions") or [])
    return problems


def load(directory):
    path = os.path.join(directory, "scenario.json")
    if not os.path.exists(path):
        raise ScenarioError("%s has no scenario.json" % directory)
    with open(path) as handle:
        try:
            raw = json.load(handle)
        except ValueError as err:
            raise ScenarioError("%s: invalid JSON: %s" % (path, err))
    problems = validate(directory, raw)
    if problems:
        raise ScenarioError("%s:\n  - %s" % (path, "\n  - ".join(problems)))
    return Scenario(directory, raw)


def discover(root, category=None, ids=None):
    """Every scenario under ``root``, sorted by category then id."""
    found = []
    if not os.path.isdir(root):
        return found
    for category_name in sorted(os.listdir(root)):
        category_dir = os.path.join(root, category_name)
        if not os.path.isdir(category_dir) or category_name.startswith("."):
            continue
        if category and category_name != category:
            continue
        for scenario_id in sorted(os.listdir(category_dir)):
            directory = os.path.join(category_dir, scenario_id)
            if not os.path.isdir(directory) or scenario_id.startswith("."):
                continue
            if ids and scenario_id not in ids:
                continue
            found.append(load(directory))
    return found
