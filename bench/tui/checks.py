#!/usr/bin/env python3
"""The assertion vocabulary of the interactive tier.

Everything here asks about an **outcome**: what the user can read on the
screen, what is on disk, what the mock was asked for, whether the process is
gone and what state the terminal was left in.  Nothing here asks about
layout, box drawing, colour, the position of a widget or any prose either CLI
authored -- the same provenance rule the scripted tier runs under
(``bench/README.md``, "Ground rules") applies unchanged.

The two text surfaces an assertion may look at:

  ``screen``  the rendered grid as the user sees it right now
  ``output``  every distinct line the terminal ever rendered

The second one matters more than it looks.  A TUI paints an overlay -- a help
page, a cost report, a permission dialog -- and then paints over it, so the
final grid plus the scrollback is not "what the user saw", only "what they
were still looking at when the scenario ended".  ``output_contains`` therefore
means *appeared at some point*, and ``output_not_contains`` means *never
appeared at all*, which is the stronger of the two and the one that catches a
leak.

Both come out of the VT model in ``vt.py``, so a CLI that repaints a line, or
paints its answer with absolute cursor moves, reads the same as one that
simply printed it.

A string an assertion names must be one of:

  * a token the scenario itself planted (in the prompt, a fixture, CLAUDE.md,
    or a mock turn's text),
  * a path or filename the scenario chose,
  * a word from the public documentation's own vocabulary for a *mode* or a
    *command* the user typed, such as ``/help`` or ``plan``.

Never a sentence either CLI wrote.
"""

import os
import re


class Failure(object):
    def __init__(self, assertion, expected, actual):
        self.assertion = assertion
        self.expected = expected
        self.actual = actual

    def as_dict(self):
        return {"assertion": self.assertion, "expected": self.expected, "actual": self.actual}


class Outcome(object):
    """Everything an assertion may read about a finished interactive run."""

    def __init__(self, screen_text, output_text, raw_bytes, exit_code, exited,
                 workdir, capture, placeholders, setup_digests, screen,
                 termios_after_exit, step_log, timed_out):
        self.screen_text = screen_text
        self.output_text = output_text
        self.raw_bytes = raw_bytes
        self.exit_code = exit_code
        self.exited = exited
        self.workdir = workdir
        self.capture = capture
        self.placeholders = placeholders
        self.setup_digests = setup_digests
        self.screen = screen
        self.termios_after_exit = termios_after_exit
        self.step_log = step_log
        self.timed_out = timed_out

    def path_of(self, declared):
        path = declared
        for key, value in self.placeholders.items():
            path = path.replace("{%s}" % key, value)
        return path if os.path.isabs(path) else os.path.join(self.workdir, path)

    def read(self, declared):
        path = self.path_of(declared)
        try:
            with open(path, "rb") as handle:
                return handle.read().decode("utf-8", "replace")
        except OSError:
            return None

    def requests(self, kind="main"):
        """Select captured requests by kind, exactly as ``bench/asserts.py`` does.

        ``"any"`` means **every** record the mock wrote, including the
        ``unknown_path`` ones it logs for a path it does not route.  That class
        must not be filtered out: the mock records the full body on an unknown
        path, so a CLI that POSTs a prompt to a versioned path, a beta path or
        anything else off-spec shows up there and nowhere else.  Dropping it
        would make "nothing reached the model" -- the tier's strongest negative
        oracle -- fail open, and would hand a scenario author a weaker check
        than the one the same spelling buys in the scripted tier.

        To exclude one specific endpoint, assert on its ``path`` rather than
        discarding a whole class of record.
        """
        if kind == "any":
            return list(self.capture)
        return [r for r in self.capture if r.get("kind") == kind]


def _trim(text, limit=600):
    if text is None:
        return None
    return text if len(text) <= limit else text[:limit] + "..."


def _tail(text, limit=900):
    if text is None:
        return None
    return text if len(text) <= limit else "..." + text[-limit:]


# ------------------------------------------------------------- process

def exit_code(outcome, spec):
    actual = outcome.exit_code
    if "equals" in spec and actual != spec["equals"]:
        return Failure("exit_code", spec["equals"], actual)
    if "not_equals" in spec and actual == spec["not_equals"]:
        return Failure("exit_code != %r" % spec["not_equals"], "anything else", actual)
    if "in" in spec and actual not in spec["in"]:
        return Failure("exit_code in %r" % (spec["in"],), spec["in"], actual)
    return None


def process_exited(outcome, spec):
    if not outcome.exited:
        return Failure("process_exited", "the process exits on its own",
                       "still running after the last step")
    return None


def process_running(outcome, spec):
    if outcome.exited:
        return Failure("process_running", "the process is still at a prompt",
                       "exited with %r" % (outcome.exit_code,))
    return None


# ----------------------------------------------------------------- text

def screen_contains(outcome, spec):
    if spec["value"] not in outcome.screen_text:
        return Failure("screen_contains", spec["value"], _tail(outcome.screen_text))
    return None


def screen_not_contains(outcome, spec):
    if spec["value"] in outcome.screen_text:
        return Failure("screen_not_contains", "absent: %r" % spec["value"],
                       _tail(outcome.screen_text))
    return None


def output_contains(outcome, spec):
    if spec["value"] not in outcome.output_text:
        return Failure("output_contains", spec["value"], _tail(outcome.output_text))
    return None


def output_not_contains(outcome, spec):
    if spec["value"] in outcome.output_text:
        return Failure("output_not_contains", "absent: %r" % spec["value"],
                       _tail(outcome.output_text))
    return None


# ---------------------------------------------------------------- files

def file_exists(outcome, spec):
    path = outcome.path_of(spec["path"])
    if not os.path.exists(path):
        return Failure("file_exists", spec["path"], "missing")
    return None


def file_not_exists(outcome, spec):
    path = outcome.path_of(spec["path"])
    if os.path.exists(path):
        return Failure("file_not_exists", "no %s" % spec["path"],
                       _trim(outcome.read(spec["path"])))
    return None


def file_contains(outcome, spec):
    body = outcome.read(spec["path"])
    if body is None:
        return Failure("file_contains", spec["value"], "%s is missing" % spec["path"])
    if spec["value"] not in body:
        return Failure("file_contains", spec["value"], _trim(body))
    return None


def file_not_contains(outcome, spec):
    body = outcome.read(spec["path"])
    if body is not None and spec["value"] in body:
        return Failure("file_not_contains", "absent: %r" % spec["value"], _trim(body))
    return None


def file_unchanged(outcome, spec):
    declared = spec["path"]
    if declared not in outcome.setup_digests:
        return Failure("file_unchanged", "a path setup.files declared", declared)
    body = outcome.read(declared)
    if body != outcome.setup_digests[declared]:
        return Failure("file_unchanged", _trim(outcome.setup_digests[declared]), _trim(body))
    return None


# ------------------------------------------------------------- requests

def request_count(outcome, spec):
    kind = spec.get("kind", "main")
    actual = len(outcome.requests(kind))
    if "equals" in spec and actual != spec["equals"]:
        return Failure("request_count[%s]" % kind, spec["equals"], actual)
    if "min" in spec and actual < spec["min"]:
        return Failure("request_count[%s] min" % kind, spec["min"], actual)
    if "max" in spec and actual > spec["max"]:
        return Failure("request_count[%s] max" % kind, spec["max"], actual)
    return None


def _request_text(record, where):
    body = record.get("body") or {}
    chunks = []
    if where in ("messages", "any"):
        chunks.append(_json_text(body.get("messages")))
    if where in ("system", "any"):
        chunks.append(_json_text(body.get("system")))
    return "\n".join(chunks)


def _json_text(value):
    if value is None:
        return ""
    if isinstance(value, str):
        return value
    if isinstance(value, list):
        return "\n".join(_json_text(item) for item in value)
    if isinstance(value, dict):
        return "\n".join(_json_text(item) for item in value.values())
    return str(value)


def request_marker(outcome, spec):
    """Did a string the SCENARIO planted come back in a request?

    This is how a scenario proves the CLI picked something up -- a @file
    mention's contents, a pasted block, the prompt itself -- without asserting
    on anything the model was told by either CLI.
    """
    kind = spec.get("kind", "main")
    where = spec.get("where", "any")
    records = outcome.requests(kind)
    index = spec.get("request_index")
    if index is not None:
        if not -len(records) <= index < len(records):
            return Failure("request_marker", "request %s[%d]" % (kind, index),
                           "only %d request(s)" % len(records))
        records = [records[index]]
    for record in records:
        if spec["value"] in _request_text(record, where):
            return None
    return Failure("request_marker", "%r in %s of a %s request" % (spec["value"], where, kind),
                   "%d request(s), none carrying it" % len(records))


def request_no_marker(outcome, spec):
    kind = spec.get("kind", "main")
    where = spec.get("where", "any")
    records = outcome.requests(kind)
    index = spec.get("request_index")
    if index is not None:
        if not -len(records) <= index < len(records):
            return Failure("request_no_marker", "request %s[%d]" % (kind, index),
                           "only %d request(s)" % len(records))
        records = [records[index]]
    for position, record in enumerate(records):
        if spec["value"] in _request_text(record, where):
            return Failure("request_no_marker",
                           "%r in no %s request" % (spec["value"], kind),
                           "found in %s request %d" % (kind, position))
    return None


def request_model(outcome, spec):
    """Which model id a request asked for -- a wire field, not prose.

    The oracle for ``/model``: a command that switches the model has to change
    the ``model`` field of the next request, whatever either CLI prints about
    it on the screen.
    """
    records = outcome.requests(spec.get("kind", "main"))
    index = spec.get("request_index", 0)
    if not records or not -len(records) <= index < len(records):
        return Failure("request_model", "request %d" % index,
                       "only %d request(s)" % len(records))
    actual = (records[index].get("body") or {}).get("model")
    if "equals" in spec and actual != spec["equals"]:
        return Failure("request_model", spec["equals"], actual)
    if "contains" in spec and (actual is None or spec["contains"] not in actual):
        return Failure("request_model", "contains %r" % spec["contains"], actual)
    if "not_contains" in spec and actual is not None and spec["not_contains"] in actual:
        return Failure("request_model", "not containing %r" % spec["not_contains"], actual)
    return None


def _tool_names(outcome, spec):
    records = outcome.requests(spec.get("kind", "main"))
    index = spec.get("request_index", 0)
    if not records or not -len(records) <= index < len(records):
        return None
    tools = (records[index].get("body") or {}).get("tools")
    tools = tools if isinstance(tools, list) else []
    return {t.get("name") for t in tools if isinstance(t, dict)}


def request_tools_include(outcome, spec):
    names = _tool_names(outcome, spec)
    if names is None:
        return Failure("request_tools_include", spec["names"], "no such request")
    missing = [n for n in spec["names"] if n not in names]
    if missing:
        return Failure("request_tools_include", spec["names"], "missing %r" % missing)
    return None


def request_tools_exclude(outcome, spec):
    names = _tool_names(outcome, spec)
    if names is None:
        return Failure("request_tools_exclude", spec["names"], "no such request")
    present = [n for n in spec["names"] if n in names]
    if present:
        return Failure("request_tools_exclude", "none of %r" % spec["names"],
                       "present %r" % present)
    return None


# ----------------------------------------------------- terminal hygiene

ESCAPE_PATTERN = re.compile(rb"\x1b|\x9b")


def no_raw_escapes(outcome, spec):
    """No ANSI escape byte reached the terminal at all.

    The oracle for ``NO_COLOR`` / ``TERM=dumb``: a CLI that honours them must
    not paint.  Checked on the raw byte stream rather than the rendered grid,
    because the grid is exactly where escapes become invisible.
    """
    allowed = int(spec.get("max", 0))
    hits = ESCAPE_PATTERN.findall(outcome.raw_bytes)
    if len(hits) > allowed:
        sample = outcome.raw_bytes
        index = sample.find(b"\x1b")
        window = sample[max(0, index - 20):index + 40]
        return Failure("no_raw_escapes", "at most %d escape byte(s)" % allowed,
                       "%d, first near %r" % (len(hits), window))
    return None


SGR_PATTERN = re.compile(rb"\x1b\[([0-9;]*)m")


def _sets_a_colour(params):
    """True when an SGR parameter list selects a foreground or background colour.

    The NO_COLOR convention is about *colour*, and nothing else: bold, dim,
    reverse video and underline are not colour, and a CLI that uses reverse
    video to mark a selection is honouring it.  So only the colour-selecting
    parameters count -- the 16 basic foreground and background codes, the
    bright ranges, the 256-colour and truecolour selectors, and the two
    defaults.
    """
    for piece in params.split(b";"):
        if not piece.isdigit():
            continue
        value = int(piece)
        if 30 <= value <= 39 or 40 <= value <= 49:
            return True
        if 90 <= value <= 97 or 100 <= value <= 107:
            return True
    return False


def no_color_escapes(outcome, spec):
    """No colour-selecting SGR sequence reached the terminal."""
    allowed = int(spec.get("max", 0))
    hits = [m.group(0) for m in SGR_PATTERN.finditer(outcome.raw_bytes)
            if _sets_a_colour(m.group(1))]
    if len(hits) > allowed:
        unique = sorted({h for h in hits})[:8]
        return Failure("no_color_escapes", "at most %d colour sequence(s)" % allowed,
                       "%d, e.g. %r" % (len(hits), unique))
    return None


def terminal_restored(outcome, spec):
    """The shell is usable again: echo back on, canonical mode back on.

    Read off the pty itself after the child is gone, which is the same thing
    the user's next shell prompt would read.  The alternate screen and the
    cursor are checked from the escape stream the child actually emitted.
    """
    problems = []
    attrs = outcome.termios_after_exit
    if attrs is None:
        problems.append("termios unreadable")
    else:
        if not attrs.get("echo"):
            problems.append("echo still off")
        if not attrs.get("icanon"):
            problems.append("canonical mode still off")
        if not attrs.get("isig"):
            problems.append("signal generation still off")
    if outcome.screen.alt_screen:
        problems.append("left on the alternate screen")
    if not outcome.screen.cursor_visible:
        problems.append("cursor left hidden")
    if outcome.screen.bracketed_paste:
        problems.append("bracketed paste left armed")
    if problems:
        return Failure("terminal_restored", "echo on, canonical on, signals on, "
                                            "primary screen, cursor visible, paste disarmed",
                       "; ".join(problems))
    return None


def alt_screen_left(outcome, spec):
    if outcome.screen.alt_screen:
        return Failure("alt_screen_left", "back on the primary screen",
                       "still on the alternate screen")
    return None


def cursor_visible(outcome, spec):
    if not outcome.screen.cursor_visible:
        return Failure("cursor_visible", "cursor visible", "cursor hidden")
    return None


def max_line_width(outcome, spec):
    """No rendered line is wider than the terminal.

    The narrow-terminal oracle: a CLI that assumes 80 columns on a 40-column
    terminal spills, and the spill shows up as a line longer than the grid.
    """
    limit = int(spec["max"])
    worst = ""
    for line in outcome.output_text.splitlines():
        if len(line) > len(worst):
            worst = line
    if len(worst) > limit:
        return Failure("max_line_width", "<= %d columns" % limit,
                       "%d columns: %r" % (len(worst), worst[:160]))
    return None


def no_unknown_escapes(outcome, spec):
    """The screen model understood every escape the CLI emitted.

    A guard on the harness, not on the CLI: a sequence `vt.py` cannot parse
    is a sequence whose effect on the screen is missing from the model, which
    would quietly weaken every text assertion in the scenario.
    """
    limit = int(spec.get("max", 0))
    if outcome.screen.unknown > limit:
        return Failure("no_unknown_escapes", "at most %d" % limit,
                       "%d escape(s) the screen model does not implement"
                       % outcome.screen.unknown)
    return None


CHECKS = {
    "exit_code": exit_code,
    "process_exited": process_exited,
    "process_running": process_running,
    "screen_contains": screen_contains,
    "screen_not_contains": screen_not_contains,
    "output_contains": output_contains,
    "output_not_contains": output_not_contains,
    "file_exists": file_exists,
    "file_not_exists": file_not_exists,
    "file_contains": file_contains,
    "file_not_contains": file_not_contains,
    "file_unchanged": file_unchanged,
    "request_count": request_count,
    "request_marker": request_marker,
    "request_no_marker": request_no_marker,
    "request_model": request_model,
    "request_tools_include": request_tools_include,
    "request_tools_exclude": request_tools_exclude,
    "no_raw_escapes": no_raw_escapes,
    "no_color_escapes": no_color_escapes,
    "terminal_restored": terminal_restored,
    "alt_screen_left": alt_screen_left,
    "cursor_visible": cursor_visible,
    "max_line_width": max_line_width,
    "no_unknown_escapes": no_unknown_escapes,
}


def run(outcome, assertions):
    failures = []
    for spec in assertions:
        check = CHECKS[spec["type"]]
        try:
            failure = check(outcome, spec)
        except Exception as err:  # a malformed assertion is a failure, not a crash
            failure = Failure(spec["type"], spec, "check raised %s: %s"
                              % (type(err).__name__, err))
        if failure is not None:
            if spec.get("because"):
                failure.assertion = "%s (%s)" % (failure.assertion, spec["because"])
            failures.append(failure)
    return failures
