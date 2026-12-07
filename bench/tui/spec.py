#!/usr/bin/env python3
"""Loading, validating and binding one interactive scenario.

A scenario is a single JSON file in ``bench/tui/scenarios/``.  It is *neutral*:
it names no CLI, no key sequence that only one CLI understands, and no
dialog's wording.  It describes a world to set up, a mock script to answer
with, a sequence of things a person does at the keyboard, and the outcomes
that must hold afterwards.

    {
      "id": "ctrl-d-on-empty-input-exits",
      "title": "Ctrl-D at an empty prompt exits the session",
      "doc_url": "https://code.claude.com/docs/en/interactive-mode",
      "notes": "free text for the next human",
      "scored": true,          // false + "unscored_reason" keeps it out of
                               // the parity denominator (see README/Scoring)

      "model": "claude-sonnet-4-5-20250929",
      "timeout_sec": 120,
      "term": {"cols": 100, "rows": 30, "type": "xterm-256color"},

      "setup": {"git_init": true, "files": {"seed.txt": "hi\\n"},
                "settings": {...}, "user_settings": {...},
                "instructions": "...", "hooks": {...}, "mcp_servers": {...},
                "zcode_config": {...}, "prior_prompt": "..."},

      "cli": {"permission_mode": null, "args": [], "args_zcode": [],
              "args_reference": [], "env": {}, "env_zcode": {},
              "env_reference": {}},

      "mock": {"turns": [...], "fallback": {...}, "side": {...}},

      "steps": [{"op": "ready"}, {"op": "key", "name": "ctrl-d"},
                {"op": "await_exit", "timeout_sec": 20}],

      "assertions": [{"type": "process_exited"},
                     {"type": "terminal_restored"}]
    }

Validation is strict on purpose: an unknown step op or assertion type is a
malformed scenario (exit 2), never a silently skipped check.  A scenario with
no ``doc_url`` is inadmissible -- the provenance rule in ``bench/README.md``
applies to this tier unchanged.  ``scored: false`` is inadmissible without an
``unscored_reason``, because dropping a scenario out of the parity denominator
is a claim about what its assertions cannot tell apart and the next reader is
owed that claim in writing.
"""

import json
import os

STEP_OPS = {
    "ready",       # the neutral readiness barrier: type a planted token and delete it
    "type",        # type text, no Enter
    "submit",      # type text then Enter
    "key",         # one named key (see ptysession.KEYS)
    "keys",        # several named keys in order
    "paste",       # one bracketed-paste block
    "expect",      # wait until the rendered text shows a string (fails if not)
    "expect_absent",  # assert a string is NOT present right now
    "expect_gone",    # wait until a string stops being present
    "quiet",       # wait until output stops
    "sleep",       # unconditional pause
    "resize",      # TIOCSWINSZ + SIGWINCH
    "signal",      # send a signal to the process group
    "permission_allow",  # the adapter's affirmative answer to a permission prompt
    "permission_deny",   # the adapter's refusal
    "permission_allow_always",  # the adapter's "yes, and don't ask again" answer
    "rewind_restore_code",  # the adapter's "restore the code" answer to an open rewind menu
    "rewind_restore_conversation",  # the adapter's "restore the conversation only" answer
    "directory_trust_allow",  # the adapter's "yes, add it" answer to a directory-trust question
    "expect_file",     # wait until a path exists (fails if it never does)
    "expect_no_file",  # assert a path does NOT exist at this point in the run
    "expect_termios",  # wait until the pty's line discipline matches
    "await_exit",  # wait for the process to exit (fails if it does not)
    "snapshot",    # label the screen in the step log, for failure reports
}

ASSERT_TYPES = {
    "exit_code",
    "process_exited",
    "process_running",
    "screen_contains",
    "screen_not_contains",
    "output_contains",
    "output_not_contains",
    "file_exists",
    "file_not_exists",
    "file_contains",
    "file_not_contains",
    "file_unchanged",
    "request_count",
    "request_marker",
    "request_no_marker",
    "request_model",
    "request_tools_include",
    "request_tools_exclude",
    "no_raw_escapes",
    "no_color_escapes",
    "terminal_restored",
    "alt_screen_left",
    "cursor_visible",
    "max_line_width",
    "no_unknown_escapes",
}

DEFAULT_MODEL = "claude-sonnet-4-5-20250929"
DEFAULT_TIMEOUT = 150
DEFAULT_COLS = 100
DEFAULT_ROWS = 30
DEFAULT_TERM = "xterm-256color"


class SpecError(Exception):
    pass


def expand(value, mapping):
    """Expand ``{TOKEN}`` placeholders through any JSON structure.

    Object **keys** are expanded as well as values, exactly as the scripted
    tier's ``bench/scenario.py`` does.  ``setup.files`` is keyed by path, so a
    scenario that writes ``{COMMANDS_DIR}/x.md`` names the file in the key and
    nowhere else; leaving keys alone silently created a directory literally
    called ``{COMMANDS_DIR}`` under the work dir and the CLI never saw the
    file -- a scenario that was testing nothing while appearing to fail on the
    product.
    """
    if isinstance(value, str):
        out = value
        for key, replacement in mapping.items():
            token = "{%s}" % key
            if token in out:
                out = out.replace(token, str(replacement))
        return out
    if isinstance(value, list):
        return [expand(item, mapping) for item in value]
    if isinstance(value, dict):
        return {expand(key, mapping): expand(item, mapping) for key, item in value.items()}
    return value


class Scenario(object):
    def __init__(self, raw, path):
        self.raw = raw
        self.path = path
        self.id = raw["id"]
        self.title = raw.get("title") or self.id
        self.doc_url = raw["doc_url"]
        self.notes = raw.get("notes") or ""
        self.model = raw.get("model") or DEFAULT_MODEL
        self.timeout_sec = int(raw.get("timeout_sec") or DEFAULT_TIMEOUT)
        term = raw.get("term") or {}
        self.cols = int(term.get("cols") or DEFAULT_COLS)
        self.rows = int(term.get("rows") or DEFAULT_ROWS)
        self.term_type = term.get("type") or DEFAULT_TERM
        self.setup = raw.get("setup") or {}
        self.cli = raw.get("cli") or {}
        self.steps = raw.get("steps") or []
        self.assertions = raw.get("assertions") or []
        # A scenario whose assertions cannot tell the behaviour under test
        # from a CLI that does not implement it at all is **unscored**: it is
        # still run, still ratcheted, still a guard against the session
        # wedging, but it is kept out of the parity denominator so it cannot
        # inflate the headline number.  Declaring one costs a reason.
        self.scored = raw.get("scored", True) is not False
        self.unscored_reason = raw.get("unscored_reason") or ""

    # -- per-CLI pieces -------------------------------------------------
    def args_for(self, cli):
        return list(self.cli.get("args") or []) + list(self.cli.get("args_" + cli) or [])

    def env_for(self, cli):
        env = dict(self.cli.get("env") or {})
        env.update(self.cli.get("env_" + cli) or {})
        return {str(k): str(v) for k, v in env.items()}

    @property
    def permission_mode(self):
        return self.cli.get("permission_mode")

    def mock_script(self):
        mock = self.raw.get("mock") or {}
        return {
            "main_loop": mock.get("main_loop") or {},
            "turns": mock.get("turns") or [],
            "fallback": mock.get("fallback"),
            "side": mock.get("side"),
        }

    def bind(self, mapping):
        return Scenario(expand(self.raw, mapping), self.path)


def validate(raw, path):
    stem = os.path.splitext(os.path.basename(path))[0]
    if not isinstance(raw, dict):
        raise SpecError("%s: top level must be an object" % path)
    for key in ("id", "title", "doc_url", "steps", "assertions"):
        if not raw.get(key):
            raise SpecError("%s: missing required key %r" % (path, key))
    if raw["id"] != stem:
        raise SpecError("%s: id %r must equal the file name %r" % (path, raw["id"], stem))
    if not str(raw["doc_url"]).startswith("http"):
        raise SpecError("%s: doc_url must be a public URL" % path)
    if raw.get("scored") is False and not raw.get("unscored_reason"):
        raise SpecError("%s: scored:false needs an 'unscored_reason' saying what "
                        "the assertions cannot tell apart" % path)
    if raw.get("scored") is not False and raw.get("unscored_reason"):
        raise SpecError("%s: 'unscored_reason' without scored:false" % path)
    for step in raw["steps"]:
        if not isinstance(step, dict) or "op" not in step:
            raise SpecError("%s: every step needs an 'op'" % path)
        if step["op"] not in STEP_OPS:
            raise SpecError("%s: unknown step op %r (known: %s)"
                            % (path, step["op"], ", ".join(sorted(STEP_OPS))))
    for assertion in raw["assertions"]:
        if not isinstance(assertion, dict) or "type" not in assertion:
            raise SpecError("%s: every assertion needs a 'type'" % path)
        if assertion["type"] not in ASSERT_TYPES:
            raise SpecError("%s: unknown assertion type %r (known: %s)"
                            % (path, assertion["type"], ", ".join(sorted(ASSERT_TYPES))))
    # Every tool_use in the mock script must carry an explicit id, exactly as
    # the scripted tier requires, so a failure report can name the call.
    for turn in raw.get("mock", {}).get("turns") or []:
        for call in turn.get("tool_use") or []:
            if not call.get("id"):
                raise SpecError("%s: every mock tool_use needs an explicit id" % path)
            if not call.get("name"):
                raise SpecError("%s: every mock tool_use needs a name" % path)


def load(path):
    try:
        with open(path) as handle:
            raw = json.load(handle)
    except ValueError as err:
        raise SpecError("%s: not valid JSON: %s" % (path, err))
    validate(raw, path)
    return Scenario(raw, path)


def discover(root, ids=None):
    wanted = set(ids or [])
    found = []
    for name in sorted(os.listdir(root)):
        if not name.endswith(".json"):
            continue
        scenario = load(os.path.join(root, name))
        if wanted and scenario.id not in wanted:
            continue
        found.append(scenario)
    if wanted:
        missing = wanted - {s.id for s in found}
        if missing:
            raise SpecError("no such scenario(s): %s" % ", ".join(sorted(missing)))
    return found
