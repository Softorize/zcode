#!/usr/bin/env python3
"""The parity benchmark's assertion vocabulary.

Every assertion is a JSON object with a ``type`` key naming one of the checks
below; the remaining keys are that check's arguments.  Assertions run against
an ``Outcome``: the CLI's exit code, stdout, stderr, wall time, the scenario's
working directory, and the mock's request capture.

The vocabulary is deliberately restricted to **observable outcomes and
structure** -- exit codes, stdout shape, files on disk, how many requests were
made, which tool *names* a request advertised, whether a tool_result followed a
tool_use, whether a marker string the scenario itself planted came back.  It
has no way to assert on model-facing prose, which is how the benchmark stays
black-box: no system-prompt text, no tool descriptions, nothing proprietary
ever becomes an expectation.

To add a check, write a function and register it in ``CHECKS``.  A check
receives ``(outcome, spec)`` and returns ``None`` when it passes, or a
``Failure`` when it does not.

VOCABULARY
----------
Process:
    {"type": "exit_code", "equals": 0}
    {"type": "exit_code", "in": [0, 2]}
    {"type": "exit_code", "not_equals": 0}
    {"type": "wall_time", "max_sec": 30, "min_sec": 0}

Stdout / stderr:
    {"type": "stdout_json"}                      stdout parses as one JSON doc
    {"type": "stdout_jsonl"}                     every non-blank line is JSON
    {"type": "stdout_jsonl_any",
     "match": {"$.subtype": "session_state_changed", "$.state": "idle"},
     "min": 1}
        how many JSONL lines match every clause -- for an event a stream
        carries at an index no scenario may predict
    {"type": "stdout_contains", "value": "s"}
    {"type": "stdout_not_contains", "value": "s"}
    {"type": "stderr_contains", "value": "s"}
    {"type": "stderr_not_contains", "value": "s"}

JSON paths address the parsed stdout.  A path is dotted with optional
``[n]`` indexes and an optional leading ``$.``: ``$.usage.input_tokens``,
``messages[0].role``.  ``jsonl_line`` selects a line of JSONL stdout
instead (``-1`` is the last line, the usual result envelope).
    {"type": "json_path", "path": "$.subtype", "equals": "success"}
    {"type": "json_path", "path": "$.result", "contains": "s"}
    {"type": "json_path", "path": "$.is_error", "equals": false}
    {"type": "json_path_exists", "path": "$.session_id"}
    {"type": "json_path_type", "path": "$.usage", "is": "object"}
        is: object | array | string | number | bool | null
    {"type": "json_path", "path": "$.subtype", "equals": "success",
     "jsonl_line": -1}
``min`` / ``max`` compare a number instead of matching it, for the fields
whose documented content is "a real measurement" rather than a fixed value --
a duration a CLI leaves unimplemented is a `number` of exactly 0, which
``json_path_type`` cannot tell from a measured one.
    {"type": "json_path", "path": "$.duration_ms", "min": 1}
``json_path_differs`` compares two paths against each other, for the fields
whose contract is that they are *not* a copy of a neighbour.
    {"type": "json_path_differs", "path": "$.uuid",
     "other_path": "$.session_id", "jsonl_line": -1}

Files, relative to the scenario working directory unless absolute (a path may
use the adapter placeholders, so {CONFIG_DIR}/settings.json works):
    {"type": "file_exists", "path": "out.txt"}
    {"type": "file_not_exists", "path": "out.txt"}
    {"type": "file_equals", "path": "out.txt", "value": "hi\n"}
    {"type": "file_contains", "path": "out.txt", "value": "hi"}
    {"type": "file_not_contains", "path": "out.txt", "value": "hi"}
    {"type": "file_unchanged", "path": "seed.txt"}   byte-identical to setup
    {"type": "file_glob_exists", "glob": "{CONFIG_DIR}/**/*.jsonl",
     "min_count": 1}
    {"type": "file_glob_not_exists", "glob": "{CONFIG_DIR}/**/*.jsonl"}
        for a file the CLI names itself -- a session transcript named after
        the session id, under a directory named after the working directory.
        `**` recurses; only regular files count
    {"type": "hook_fired", "path": "hook.log", "contains": "PreToolUse"}
        file_exists plus an optional substring; names the intent in a report

Requests (``main`` requests only, unless ``kind`` says otherwise -- side
traffic such as title generation never shifts an index):
    {"type": "request_count", "equals": 2}
    {"type": "request_count", "min": 1, "max": 3}
    {"type": "request_count", "kind": "side", "max": 2}
    {"type": "request_tools_include", "names": ["Write", "Edit"],
     "request_index": 0}
    {"type": "request_tools_exclude", "names": ["Bash"], "request_index": 0}
    {"type": "request_marker", "value": "MARKER", "where": "any",
     "request_index": 0}
    {"type": "request_marker_absent", "value": "MARKER", "where": "any",
     "request_index": 0}
        the negation, for a file the docs say loads on demand rather than
        at launch: absent from request 0, present in a later one
        where: system | messages | any -- is the scenario's own marker
        string present in the request's system blocks or message content?
    {"type": "tool_result", "request_index": 1, "tool_use_id": "toolu_1",
     "is_error": false, "content_contains": "created"}
        also "content_not_contains": "s" and "content_matches": "<regex>"
        (re.DOTALL), for a result that must exclude something or must come
        back in a particular order, and "content_block_types": ["image"]
        for a result whose content must be blocks of those types (an image
        Read comes back as a visual block, not as text)
        the N-th main-loop request carries a tool_result block for that
        tool_use id, with that error flag and content substring
    {"type": "tool_result_absent", "request_index": 1,
     "tool_use_id": "toolu_1"}
    {"type": "tool_result_match_count", "request_index": 1,
     "tool_use_id": "toolu_1", "pattern": "glob-cap-\\d{3}\\.txt",
     "equals": 100}
        how many times a regex matches in a result, for a documented *cap* on
        how much a tool returns.  The pattern names only strings the scenario
        itself planted, and the answer is a count, so a cap can be pinned
        without reading the tool's own truncation wording
    {"type": "tool_result_error_count", "request_index": 1,
     "tool_use_ids": ["toolu_1", "toolu_2"], "equals": 1}
        how many of several tool_use ids came back as errors, without saying
        which -- for a parallel batch, whose order no doc prescribes
    {"type": "no_request_to", "path_contains": "/v1/complete"}

Wire protocol -- the structure of what the CLI actually sent.  Every argument
is a count, a type name, a header name, or an id the scenario itself planted,
so none of these can express an expectation about model-facing prose:
    {"type": "request_model", "request_index": 0,
     "equals": "claude-sonnet-4-5-20250929"}
    {"type": "request_model", "request_index": 0, "contains": "claude-sonnet",
     "not_equals": "sonnet"}
        the `model` field the CLI asked for -- did --model (or an alias)
        actually reach the request?
    {"type": "request_cache_control", "request_index": 0, "where": "system",
     "min": 1, "max": 4}
        prompt-caching breakpoints in tools | system | messages | any
    {"type": "request_header", "name": "X-Bench-Marker", "equals": "V"}
    {"type": "request_header", "name": "X-Bench-Marker", "absent": true}
        a header the capture kept; credential-looking headers are dropped by
        mockapi.py before the record is written, so they are never visible
    {"type": "request_block", "request_index": 1, "role": "assistant",
     "block_type": "thinking", "min": 1}
        how many content blocks of a type a role's messages carry
    {"type": "tool_result_order", "request_index": 1,
     "tool_use_ids": ["toolu_a", "toolu_b"], "same_message": true,
     "first_in_content": true, "ordered": false}
        the documented reply shape: one tool_result per tool_use, all in one
        user message, ahead of any text in that message.  "ordered": false
        compares the ids as a set, which is what a parallel turn requires --
        the docs prescribe no execution order
"""

import glob as globlib
import json
import os
import re


class Failure(object):
    __slots__ = ("assertion", "expected", "actual")

    def __init__(self, assertion, expected, actual):
        self.assertion = assertion
        self.expected = expected
        self.actual = actual

    def as_dict(self):
        return {
            "assertion": self.assertion,
            "expected": self.expected,
            "actual": self.actual,
        }

    def __str__(self):
        return "%s: expected %s, actual %s" % (self.assertion, self.expected, self.actual)


class Outcome(object):
    """Everything an assertion may look at after a CLI run."""

    def __init__(self, exit_code, stdout, stderr, wall_sec, workdir, capture,
                 placeholders=None, setup_digests=None, timed_out=False):
        self.exit_code = exit_code
        self.stdout = stdout
        self.stderr = stderr
        self.wall_sec = wall_sec
        self.workdir = workdir
        self.capture = capture or []
        self.placeholders = placeholders or {}
        self.setup_digests = setup_digests or {}
        self.timed_out = timed_out

    def requests(self, kind="main"):
        if kind == "any":
            return list(self.capture)
        return [r for r in self.capture if r.get("kind") == kind]

    def resolve(self, path):
        for name, value in self.placeholders.items():
            path = path.replace("{%s}" % name, value)
        if os.path.isabs(path):
            return path
        return os.path.join(self.workdir, path)

    def read(self, path):
        full = self.resolve(path)
        if not os.path.exists(full):
            return None
        with open(full, "rb") as handle:
            return handle.read().decode("utf-8", "replace")

    def stdout_doc(self, line=None):
        """Parse stdout as JSON, or select one line of JSONL."""
        if line is None:
            return json.loads(self.stdout)
        lines = [l for l in self.stdout.splitlines() if l.strip()]
        if not lines:
            raise ValueError("stdout has no lines")
        return json.loads(lines[line])


# ---------------------------------------------------------------- helpers

def _label(spec):
    extra = {k: v for k, v in spec.items() if k != "type"}
    return "%s %s" % (spec["type"], json.dumps(extra, sort_keys=True)) if extra else spec["type"]


def _dig(doc, path):
    """Walk a dotted/indexed path.  Raises KeyError with the failing prefix."""
    cursor = doc
    walked = []
    tokens = [t for t in re.split(r"\.(?![^\[]*\])", path.lstrip("$").lstrip(".")) if t]
    for token in tokens:
        name = token.split("[")[0]
        indexes = [int(m) for m in re.findall(r"\[(-?\d+)\]", token)]
        if name:
            if not isinstance(cursor, dict) or name not in cursor:
                raise KeyError(".".join(walked + [name]))
            cursor = cursor[name]
            walked.append(name)
        for index in indexes:
            if not isinstance(cursor, list) or index >= len(cursor) or index < -len(cursor):
                raise KeyError("%s[%d]" % (".".join(walked), index))
            cursor = cursor[index]
            walked.append("[%d]" % index)
    return cursor


def _bounds(spec, value, name):
    if "equals" in spec and value != spec["equals"]:
        return Failure(_label(spec), "%s == %r" % (name, spec["equals"]), value)
    if "min" in spec and value < spec["min"]:
        return Failure(_label(spec), "%s >= %r" % (name, spec["min"]), value)
    if "max" in spec and value > spec["max"]:
        return Failure(_label(spec), "%s <= %r" % (name, spec["max"]), value)
    return None


def _pick_request(outcome, spec):
    """(request, failure) -- the request an assertion targets."""
    kind = spec.get("kind", "main")
    requests = outcome.requests(kind)
    index = spec.get("request_index", 0)
    try:
        return requests[index], None
    except IndexError:
        return None, Failure(
            _label(spec),
            "a %s request at index %d" % (kind, index),
            "only %d %s request(s) were made" % (len(requests), kind),
        )


def _tool_names(request):
    tools = (request.get("body") or {}).get("tools")
    tools = tools if isinstance(tools, list) else []
    return [t.get("name") for t in tools if isinstance(t, dict)]


def _flatten_text(node, out):
    """Collect every string that is message/system content, not a key name."""
    if isinstance(node, str):
        out.append(node)
    elif isinstance(node, list):
        for item in node:
            _flatten_text(item, out)
    elif isinstance(node, dict):
        for key in ("text", "content", "thinking", "input"):
            if key in node:
                _flatten_text(node[key], out)
        if node.get("type") == "tool_use" and isinstance(node.get("input"), dict):
            _flatten_text(list(node["input"].values()), out)


def _tool_results(request):
    body = request.get("body") or {}
    found = []
    for message in body.get("messages") or []:
        content = message.get("content")
        if not isinstance(content, list):
            continue
        for block in content:
            if isinstance(block, dict) and block.get("type") == "tool_result":
                found.append(block)
    return found


# ----------------------------------------------------------------- checks

def check_exit_code(outcome, spec):
    if outcome.timed_out:
        return Failure(_label(spec), "the CLI to exit", "it hit the scenario timeout")
    if "equals" in spec and outcome.exit_code != spec["equals"]:
        return Failure(_label(spec), "exit code %r" % spec["equals"], outcome.exit_code)
    if "not_equals" in spec and outcome.exit_code == spec["not_equals"]:
        return Failure(_label(spec), "exit code != %r" % spec["not_equals"], outcome.exit_code)
    if "in" in spec and outcome.exit_code not in spec["in"]:
        return Failure(_label(spec), "exit code in %r" % (spec["in"],), outcome.exit_code)
    return None


def check_wall_time(outcome, spec):
    bounds = {"type": spec["type"]}
    if "min_sec" in spec:
        bounds["min"] = spec["min_sec"]
    if "max_sec" in spec:
        bounds["max"] = spec["max_sec"]
    return _bounds(bounds, round(outcome.wall_sec, 3), "wall seconds")


def check_stdout_json(outcome, spec):
    try:
        outcome.stdout_doc()
    except ValueError as err:
        return Failure(_label(spec), "stdout to be one JSON document",
                       "%s; stdout starts %r" % (err, outcome.stdout[:200]))
    return None


def check_stdout_jsonl(outcome, spec):
    lines = [l for l in outcome.stdout.splitlines() if l.strip()]
    if not lines:
        return Failure(_label(spec), "at least one JSONL line", "stdout was empty")
    for number, line in enumerate(lines, 1):
        try:
            json.loads(line)
        except ValueError as err:
            return Failure(_label(spec), "every stdout line to be JSON",
                           "line %d is not: %s (%r)" % (number, err, line[:200]))
    return None


def _contains(spec, haystack, name):
    value = spec["value"]
    if spec.get("negate"):
        if value in haystack:
            return Failure(_label(spec), "%s not to contain %r" % (name, value),
                           "it does")
        return None
    if value not in haystack:
        return Failure(_label(spec), "%s to contain %r" % (name, value),
                       haystack[-600:] if haystack else "<empty>")
    return None


def check_stdout_contains(outcome, spec):
    return _contains(spec, outcome.stdout, "stdout")


def check_stdout_not_contains(outcome, spec):
    return _contains(dict(spec, negate=True), outcome.stdout, "stdout")


def check_stderr_contains(outcome, spec):
    return _contains(spec, outcome.stderr, "stderr")


def check_stderr_not_contains(outcome, spec):
    return _contains(dict(spec, negate=True), outcome.stderr, "stderr")


def _stdout_value(outcome, spec):
    doc = outcome.stdout_doc(spec.get("jsonl_line"))
    return _dig(doc, spec["path"])


def check_json_path(outcome, spec):
    try:
        value = _stdout_value(outcome, spec)
    except ValueError as err:
        return Failure(_label(spec), "stdout to be JSON", str(err))
    except KeyError as err:
        return Failure(_label(spec), "path %s to exist" % spec["path"],
                       "missing at %s" % err.args[0])
    if "equals" in spec and value != spec["equals"]:
        return Failure(_label(spec), spec["equals"], value)
    if "not_equals" in spec and value == spec["not_equals"]:
        return Failure(_label(spec), "!= %r" % spec["not_equals"], value)
    if "contains" in spec:
        if not isinstance(value, (str, list)) or spec["contains"] not in value:
            return Failure(_label(spec), "to contain %r" % spec["contains"], value)
    if "in" in spec and value not in spec["in"]:
        return Failure(_label(spec), "one of %r" % (spec["in"],), value)
    for key, want, ok in (("min", ">= %r", lambda v, b: v >= b),
                          ("max", "<= %r", lambda v, b: v <= b)):
        if key not in spec:
            continue
        bound = spec[key]
        if isinstance(value, bool) or not isinstance(value, (int, float)):
            return Failure(_label(spec), want % bound, "not a number (%r)" % (value,))
        if not ok(value, bound):
            return Failure(_label(spec), want % bound, value)
    return None


def check_json_path_exists(outcome, spec):
    try:
        _stdout_value(outcome, spec)
    except ValueError as err:
        return Failure(_label(spec), "stdout to be JSON", str(err))
    except KeyError as err:
        return Failure(_label(spec), "path %s to exist" % spec["path"],
                       "missing at %s" % err.args[0])
    return None


def check_json_path_absent(outcome, spec):
    """The negation of json_path_exists: the path must NOT be in stdout's JSON.

    It exists for the documented "the field is simply not there" shapes of the
    result envelope -- a run that ends with no structured output, for instance --
    where a script is told to check for the key before reading it.  stdout must
    still parse as JSON, so a crashed run cannot pass this vacuously.
    """
    try:
        value = _stdout_value(outcome, spec)
    except ValueError as err:
        return Failure(_label(spec), "stdout to be JSON", str(err))
    except KeyError:
        return None
    return Failure(_label(spec), "path %s to be absent" % spec["path"],
                   "it is present (%r)" % (value,))


def check_json_path_not_contains(outcome, spec):
    """The negation of ``json_path``'s ``contains`` clause.

    ``json_path`` can say "this array holds that entry"; nothing could say "and
    it does not hold this other one".  The documented switches that *take an
    entry away* from an inventory the init event publishes -- a bundled skill a
    lockdown removed, a slash command an operator hid -- need the negative, and
    they need it on the same array a sibling scenario asserts positively, so one
    pair pins "this went and that stayed".

    The path must exist and address an array or a string; a run that lost the
    field altogether fails rather than passing vacuously.
    """
    try:
        value = _stdout_value(outcome, spec)
    except ValueError as err:
        return Failure(_label(spec), "stdout to be JSON", str(err))
    except KeyError as err:
        return Failure(_label(spec), "path %s to exist" % spec["path"],
                       "missing at %s" % err.args[0])
    if not isinstance(value, (str, list)):
        return Failure(_label(spec), "an array or a string at %s" % spec["path"],
                       "%r" % (value,))
    if spec["value"] in value:
        return Failure(_label(spec), "NOT to contain %r" % spec["value"], value)
    return None


JSON_TYPES = {
    "object": dict,
    "array": list,
    "string": str,
    "number": (int, float),
    "bool": bool,
    "null": type(None),
}


def check_json_path_type(outcome, spec):
    try:
        value = _stdout_value(outcome, spec)
    except ValueError as err:
        return Failure(_label(spec), "stdout to be JSON", str(err))
    except KeyError as err:
        return Failure(_label(spec), "path %s to exist" % spec["path"],
                       "missing at %s" % err.args[0])
    want = JSON_TYPES.get(spec["is"])
    if want is None:
        return Failure(_label(spec), "a known JSON type", "unknown type %r" % spec["is"])
    if spec["is"] == "number" and isinstance(value, bool):
        return Failure(_label(spec), "a number", "a bool")
    if not isinstance(value, want):
        return Failure(_label(spec), "type %s" % spec["is"], type(value).__name__)
    return None


def check_json_path_differs(outcome, spec):
    """Two JSON paths of the same stdout must not hold the same value.

    Some documented fields are defined by being *distinct* from a neighbour
    rather than by any value of their own: a stream event's ``uuid`` next to
    the run-wide ``session_id``, or one event's ``uuid`` next to the next
    event's.  A type check passes when a CLI fills such a field by copying the
    id it already has, so the contract needs a comparison.  ``other_path``
    names the second path and ``other_jsonl_line`` lets it come from a
    different JSONL line, so one assertion covers both shapes.

        {"type": "json_path_differs", "path": "$.uuid",
         "other_path": "$.session_id", "jsonl_line": -1}
        {"type": "json_path_differs", "path": "$.uuid", "jsonl_line": 0,
         "other_path": "$.uuid", "other_jsonl_line": -1}
    """
    other = dict(spec)
    other["path"] = spec["other_path"]
    if "other_jsonl_line" in spec:
        other["jsonl_line"] = spec["other_jsonl_line"]
    elif "jsonl_line" in spec:
        other["jsonl_line"] = spec["jsonl_line"]
    try:
        left = _stdout_value(outcome, spec)
        right = _stdout_value(outcome, other)
    except ValueError as err:
        return Failure(_label(spec), "stdout to be JSON", str(err))
    except KeyError as err:
        return Failure(_label(spec), "both paths to exist",
                       "missing at %s" % err.args[0])
    if left == right:
        return Failure(_label(spec),
                       "%s to differ from %s" % (spec["path"], spec["other_path"]),
                       "both are %r" % (left,))
    return None


def check_stdout_jsonl_any(outcome, spec):
    """How many JSONL stdout lines match every clause in ``match``.

    The fixed-index ``jsonl_line`` form cannot express "one of the lines is
    this event": a stream's length is not something a scenario may predict,
    since a CLI is free to emit more or fewer events around the ones under
    test.  This counts the lines on which every clause holds.

    Each clause compares a JSON path against a value the scenario itself
    states, and ``exists`` names paths that must merely be present, so the
    check can no more read model-facing prose than ``json_path`` can.

        {"type": "stdout_jsonl_any",
         "match": {"$.subtype": "session_state_changed", "$.state": "idle"},
         "min": 1}
        {"type": "stdout_jsonl_any", "match": {"$.subtype": "hook_response"},
         "exists": ["$.uuid"], "equals": 0}

    ``min``/``max``/``equals`` bound the count; the default is at least one.
    """
    clauses = spec.get("match") or {}
    required = spec.get("exists") or []
    lines = [l for l in outcome.stdout.splitlines() if l.strip()]
    matched = 0
    for line in lines:
        try:
            doc = json.loads(line)
        except ValueError:
            continue
        ok = True
        for path, wanted in sorted(clauses.items()):
            try:
                if _dig(doc, path) != wanted:
                    ok = False
                    break
            except KeyError:
                ok = False
                break
        if ok:
            for path in required:
                try:
                    _dig(doc, path)
                except KeyError:
                    ok = False
                    break
        if ok:
            matched += 1
    bounds = dict(spec)
    if not any(k in bounds for k in ("min", "max", "equals")):
        bounds["min"] = 1
    return _bounds(bounds, matched,
                   "JSONL stdout lines matching %s" % json.dumps(clauses, sort_keys=True))


def check_file_exists(outcome, spec):
    if not os.path.exists(outcome.resolve(spec["path"])):
        return Failure(_label(spec), "%s to exist" % spec["path"],
                       "it does not (looked at %s)" % outcome.resolve(spec["path"]))
    return None


def check_file_not_exists(outcome, spec):
    if os.path.exists(outcome.resolve(spec["path"])):
        return Failure(_label(spec), "%s not to exist" % spec["path"], "it does")
    return None


def check_file_equals(outcome, spec):
    body = outcome.read(spec["path"])
    if body is None:
        return Failure(_label(spec), "%s to exist" % spec["path"], "it does not")
    want = spec["value"]
    if spec.get("strip"):
        body, want = body.strip(), want.strip()
    if body != want:
        return Failure(_label(spec), want, body)
    return None


def check_file_contains(outcome, spec):
    body = outcome.read(spec["path"])
    if body is None:
        return Failure(_label(spec), "%s to exist" % spec["path"], "it does not")
    if spec["value"] not in body:
        return Failure(_label(spec), "%s to contain %r" % (spec["path"], spec["value"]), body)
    return None


def check_file_not_contains(outcome, spec):
    body = outcome.read(spec["path"])
    if body is None:
        return None
    if spec["value"] in body:
        return Failure(_label(spec),
                       "%s not to contain %r" % (spec["path"], spec["value"]), body)
    return None


def check_file_unchanged(outcome, spec):
    path = spec["path"]
    before = outcome.setup_digests.get(path)
    if before is None:
        return Failure(_label(spec), "%s to have been created by setup" % path,
                       "the scenario's setup never wrote it, so 'unchanged' is meaningless")
    after = outcome.read(path)
    if after is None:
        return Failure(_label(spec), "%s to still exist" % path, "it was deleted")
    if after != before:
        return Failure(_label(spec), before, after)
    return None


def _glob_matches(outcome, spec):
    pattern = outcome.resolve(spec["glob"])
    return pattern, sorted(p for p in globlib.glob(pattern, recursive=True)
                           if os.path.isfile(p))


def check_file_glob_exists(outcome, spec):
    """At least `min_count` (default 1) files match the pattern.

    For a file whose name a CLI chooses -- a session transcript named after
    the session id, sitting in a directory named after the working directory
    -- the exact path is not something a neutral scenario can spell.
    """
    pattern, found = _glob_matches(outcome, spec)
    want = spec.get("min_count", 1)
    if len(found) < want:
        return Failure(_label(spec), "at least %d file(s) matching %s" % (want, pattern),
                       "%d matched: %s" % (len(found), found))
    return None


def check_file_glob_not_exists(outcome, spec):
    pattern, found = _glob_matches(outcome, spec)
    if found:
        return Failure(_label(spec), "no file matching %s" % pattern, found)
    return None


def check_hook_fired(outcome, spec):
    body = outcome.read(spec["path"])
    if body is None:
        return Failure(_label(spec), "the hook to write %s" % spec["path"],
                       "the file was never created, so the hook did not run")
    if "contains" in spec and spec["contains"] not in body:
        return Failure(_label(spec),
                       "the hook's output to contain %r" % spec["contains"], body)
    return None


def check_request_count(outcome, spec):
    kind = spec.get("kind", "main")
    return _bounds(spec, len(outcome.requests(kind)), "%s request count" % kind)


def check_request_tools_include(outcome, spec):
    request, failure = _pick_request(outcome, spec)
    if failure:
        return failure
    names = _tool_names(request)
    missing = [n for n in spec["names"] if n not in names]
    if missing:
        return Failure(_label(spec), "tools named %r" % (spec["names"],),
                       "missing %r; advertised %r" % (missing, sorted(names)))
    return None


def check_request_tools_exclude(outcome, spec):
    request, failure = _pick_request(outcome, spec)
    if failure:
        return failure
    names = _tool_names(request)
    present = [n for n in spec["names"] if n in names]
    if present:
        return Failure(_label(spec), "no tool named %r" % (spec["names"],),
                       "found %r" % present)
    return None


def check_request_marker(outcome, spec):
    request, failure = _pick_request(outcome, spec)
    if failure:
        return failure
    body = request.get("body") or {}
    where = spec.get("where", "any")
    chunks = []
    if where in ("system", "any"):
        _flatten_text(body.get("system"), chunks)
    if where in ("messages", "any"):
        _flatten_text(body.get("messages"), chunks)
    if any(spec["value"] in chunk for chunk in chunks):
        return None
    return Failure(
        _label(spec),
        "the marker %r in the request's %s" % (spec["value"], where),
        "not present (%d text chunk(s) searched)" % len(chunks),
    )


def check_request_marker_absent(outcome, spec):
    """The negation of request_marker: the planted string must NOT have arrived.

    This is what lets a scenario pin a *conditional* load -- a subdirectory
    CLAUDE.md or a path-scoped rule that the docs say loads on demand rather
    than at launch -- by asserting the marker is missing from the first
    request and present in a later one.
    """
    request, failure = _pick_request(outcome, spec)
    if failure:
        return failure
    body = request.get("body") or {}
    where = spec.get("where", "any")
    chunks = []
    if where in ("system", "any"):
        _flatten_text(body.get("system"), chunks)
    if where in ("messages", "any"):
        _flatten_text(body.get("messages"), chunks)
    hits = sum(1 for chunk in chunks if spec["value"] in chunk)
    if not hits:
        return None
    return Failure(
        _label(spec),
        "the marker %r absent from the request's %s" % (spec["value"], where),
        "it is present in %d of %d text chunk(s)" % (hits, len(chunks)),
    )


def check_request_marker_block(outcome, spec):
    """Which *block* a planted marker landed in, and how that block is cached.

    The only thing it reads is a marker the scenario itself planted, exactly as
    ``request_marker`` does; what it adds is the block boundary around that
    marker, which is structure rather than prose.  Two questions no other check
    can answer:

      * ``cache_control: true`` -- the block holding the marker carries a
        prompt-caching breakpoint of its own.  ``request_cache_control`` counts
        breakpoints in a whole field, which cannot say *which* block got one,
        and a CLI's own prompt stack spends breakpoints there too.
      * ``without`` -- a second planted marker is NOT in that same block, i.e.
        the two markers were split apart rather than shipped as one block.

    Together they pin a documented split-and-cache (the
    ``__SYSTEM_PROMPT_DYNAMIC_BOUNDARY__`` line) without asserting anything
    about how many blocks a CLI puts in the field in total, which is its own
    business and differs between CLIs.

    ``where`` is system | messages (default system).
    """
    request, failure = _pick_request(outcome, spec)
    if failure:
        return failure
    body = request.get("body") or {}
    where = spec.get("where", "system")
    field = body.get(where)
    if isinstance(field, str):
        return Failure(_label(spec), "%s as a list of content blocks" % where,
                       "it is a plain string, which has no blocks to cache")
    if not isinstance(field, list):
        return Failure(_label(spec), "%s as a list of content blocks" % where,
                       "it is %s" % type(field).__name__)

    # A message's content is itself a list of blocks, so flatten one level for
    # `messages` and leave `system` (already a block list) alone.
    blocks = []
    for item in field:
        if not isinstance(item, dict):
            continue
        inner = item.get("content")
        if where == "messages" and isinstance(inner, list):
            blocks.extend(b for b in inner if isinstance(b, dict))
        else:
            blocks.append(item)

    value = spec["value"]
    holders = []
    for block in blocks:
        text = []
        _flatten_text(block, text)
        if any(value in chunk for chunk in text):
            holders.append((block, text))
    if not holders:
        return Failure(
            _label(spec),
            "a %s block holding the marker %r" % (where, value),
            "no block holds it (%d block(s) searched)" % len(blocks),
        )

    if spec.get("cache_control"):
        if not any(isinstance(block.get("cache_control"), dict)
                   for block, _ in holders):
            return Failure(
                _label(spec),
                "the %s block holding %r to carry a cache_control breakpoint" % (where, value),
                "none of the %d block(s) holding it does" % len(holders),
            )

    other = spec.get("without")
    if other is not None:
        for block, text in holders:
            if any(other in chunk for chunk in text):
                return Failure(
                    _label(spec),
                    "%r and %r in different %s blocks" % (value, other, where),
                    "one block holds both, so the field was not split there",
                )
    return None


def check_tool_result(outcome, spec):
    request, failure = _pick_request(outcome, spec)
    if failure:
        return failure
    results = _tool_results(request)
    wanted = spec.get("tool_use_id")
    matches = [r for r in results if wanted is None or r.get("tool_use_id") == wanted]
    if not matches:
        return Failure(
            _label(spec),
            "a tool_result for tool_use id %r" % wanted,
            "request has tool_result ids %r" % [r.get("tool_use_id") for r in results],
        )
    block = matches[0]
    if "is_error" in spec:
        actual = bool(block.get("is_error", False))
        if actual != bool(spec["is_error"]):
            return Failure(_label(spec), "is_error == %r" % spec["is_error"], actual)
    if "content_contains" in spec:
        chunks = []
        _flatten_text(block.get("content"), chunks)
        joined = "\n".join(chunks)
        if spec["content_contains"] not in joined:
            return Failure(_label(spec),
                           "tool_result content to contain %r" % spec["content_contains"],
                           joined[:600] or "<empty>")
    if "content_not_contains" in spec:
        chunks = []
        _flatten_text(block.get("content"), chunks)
        joined = "\n".join(chunks)
        if spec["content_not_contains"] in joined:
            return Failure(
                _label(spec),
                "tool_result content NOT to contain %r" % spec["content_not_contains"],
                joined[:600] or "<empty>")
    if "content_matches" in spec:
        chunks = []
        _flatten_text(block.get("content"), chunks)
        joined = "\n".join(chunks)
        if re.search(spec["content_matches"], joined, re.DOTALL) is None:
            return Failure(_label(spec),
                           "tool_result content to match /%s/" % spec["content_matches"],
                           joined[:600] or "<empty>")
    if "content_block_types" in spec:
        content = block.get("content")
        present = [b.get("type") for b in content
                   if isinstance(b, dict)] if isinstance(content, list) else []
        missing = [t for t in spec["content_block_types"] if t not in present]
        if missing:
            return Failure(
                _label(spec),
                "tool_result content to carry block type(s) %r" % (spec["content_block_types"],),
                "missing %r; content blocks are %r" % (missing, present)
                if present else "content is not a list of blocks (%s)" % type(content).__name__,
            )
    return None


def check_tool_result_absent(outcome, spec):
    request, failure = _pick_request(outcome, spec)
    if failure:
        return failure
    ids = [r.get("tool_use_id") for r in _tool_results(request)]
    if spec.get("tool_use_id") in ids:
        return Failure(_label(spec),
                       "no tool_result for %r" % spec["tool_use_id"], "one is present")
    return None


def check_tool_result_match_count(outcome, spec):
    """How many times a regex matches inside one tool_result's content.

    This exists for a documented *cap* on how much a tool hands back -- Glob's
    hundred-file ceiling is the one it was added for.  A cap cannot be checked
    with ``content_contains``, because the interesting fact is a number, and it
    must not be checked by looking for the tool's own truncation wording, which
    is prose the reference authored and out of bounds.  So the scenario plants
    N files whose names it chose, matches those names, and bounds the count.

        {"type": "tool_result_match_count", "request_index": 1,
         "tool_use_id": "toolu_1", "pattern": "glob-cap-\\d{3}\\.txt",
         "equals": 100}

    ``equals`` / ``min`` / ``max`` bound the count; the default is at least one,
    so a result that carries nothing cannot pass vacuously.
    """
    request, failure = _pick_request(outcome, spec)
    if failure:
        return failure
    results = _tool_results(request)
    wanted = spec.get("tool_use_id")
    matches = [r for r in results if wanted is None or r.get("tool_use_id") == wanted]
    if not matches:
        return Failure(
            _label(spec),
            "a tool_result for tool_use id %r" % wanted,
            "request has tool_result ids %r" % [r.get("tool_use_id") for r in results],
        )
    chunks = []
    _flatten_text(matches[0].get("content"), chunks)
    joined = "\n".join(chunks)
    count = len(re.findall(spec["pattern"], joined, re.DOTALL))
    bounds = {"type": spec["type"]}
    for name in ("equals", "min", "max"):
        if name in spec:
            bounds[name] = spec[name]
    if len(bounds) == 1:
        bounds["min"] = 1
    return _bounds(bounds, count,
                   "matches of /%s/ in the tool_result" % spec["pattern"])


def check_tool_result_error_count(outcome, spec):
    """How many of several tool_use ids came back as errors, without saying which.

    The calls in one parallel assistant message have no documented order, so a
    scenario that names WHICH of them a limit refuses asserts more than the
    docs do: a CLI that refused the other one would be equally faithful.  This
    counts the error results among ``tool_use_ids`` and bounds the count, so
    "exactly one of these two was refused" is expressible.

        {"type": "tool_result_error_count", "request_index": 1,
         "tool_use_ids": ["toolu_1", "toolu_2"], "equals": 1}

    ``min`` / ``max`` / ``equals`` bound the count; the default is at least
    one.  Every named id must have a tool_result in that request, because a
    count taken over a half-answered batch would not mean anything.

    ``"request_index": "any"`` looks for the ids across *every* request of the
    kind instead of one.  That is the right setting when the batch under test
    runs concurrently -- two background subagents, say -- because then which
    request carries a given result is decided by the scheduler and not by
    anything the docs say.  Pinning an absolute index there asserts more than
    the documentation does, and turns machine load into a benchmark failure.
    """
    if spec.get("request_index") == "any":
        requests = outcome.requests(spec.get("kind", "main"))
        where = "any %s request" % spec.get("kind", "main")
    else:
        request, failure = _pick_request(outcome, spec)
        if failure:
            return failure
        requests = [request]
        where = "request"
    by_id = {}
    for request in requests:
        for block in _tool_results(request):
            by_id.setdefault(block.get("tool_use_id"), block)
    wanted = list(spec.get("tool_use_ids") or [])
    missing = [i for i in wanted if i not in by_id]
    if missing:
        return Failure(
            _label(spec),
            "a tool_result for every id in %r" % (wanted,),
            "no tool_result for %r; %s has ids %r" % (missing, where, sorted(by_id)),
        )
    errors = [i for i in wanted if bool(by_id[i].get("is_error", False))]
    bounds = dict(spec)
    if not any(k in bounds for k in ("min", "max", "equals")):
        bounds["min"] = 1
    return _bounds(bounds, len(errors),
                   "error tool_results among %s" % json.dumps(wanted))


def check_no_request_to(outcome, spec):
    needle = spec["path_contains"]
    hits = [r["path"] for r in outcome.capture if needle in r.get("path", "")]
    if hits:
        return Failure(_label(spec), "no request whose path contains %r" % needle, hits)
    return None


# ------------------------------------------------- wire-protocol checks
# These five look at the *structure* of what the CLI put on the wire -- which
# model id it asked for, whether cache breakpoints are present, whether a
# header it was told to add arrived, how many blocks of a type a role's
# messages carry, and the order of tool_result blocks.  None of them can read
# model-facing prose: every argument is a count, a type name, a header name or
# an id the scenario itself planted.


def check_request_model(outcome, spec):
    """The `model` field the CLI actually asked for.

    Proves --model (or an alias) reached the request rather than being
    dropped in favour of the CLI's own default.
    """
    request, failure = _pick_request(outcome, spec)
    if failure:
        return failure
    value = (request.get("body") or {}).get("model")
    if "equals" in spec and value != spec["equals"]:
        return Failure(_label(spec), "model == %r" % spec["equals"], value)
    if "not_equals" in spec and value == spec["not_equals"]:
        return Failure(_label(spec), "model != %r" % spec["not_equals"], value)
    if "contains" in spec:
        if not isinstance(value, str) or spec["contains"] not in value:
            return Failure(_label(spec), "model containing %r" % spec["contains"], value)
    return None


def _cache_breakpoints(node):
    """Count `cache_control` keys anywhere under a request fragment."""
    if isinstance(node, dict):
        found = 1 if isinstance(node.get("cache_control"), dict) else 0
        return found + sum(_cache_breakpoints(v) for k, v in node.items()
                           if k != "cache_control")
    if isinstance(node, list):
        return sum(_cache_breakpoints(item) for item in node)
    return 0


def check_request_cache_control(outcome, spec):
    """How many prompt-caching breakpoints a request carries.

    ``where`` is tools | system | messages | any (default any).  The public
    rule the scenarios lean on: a breakpoint goes on a block in tools, system
    or messages, and a request may carry at most four of them.
    """
    request, failure = _pick_request(outcome, spec)
    if failure:
        return failure
    body = request.get("body") or {}
    where = spec.get("where", "any")
    if where == "any":
        fragment = {k: body.get(k) for k in ("tools", "system", "messages")}
        fragment["cache_control"] = body.get("cache_control")
    else:
        fragment = body.get(where)
    count = _cache_breakpoints(fragment)
    bounds = {"type": spec["type"]}
    for name in ("equals", "min", "max"):
        if name in spec:
            bounds[name] = spec[name]
    return _bounds(bounds, count, "cache_control breakpoints in %s" % where)


def _cache_ttls(node):
    """Every `cache_control` block's `ttl` under a fragment, missing ones as None."""
    if isinstance(node, dict):
        found = []
        control = node.get("cache_control")
        if isinstance(control, dict):
            found.append(control.get("ttl"))
        for key, value in node.items():
            if key != "cache_control":
                found.extend(_cache_ttls(value))
        return found
    if isinstance(node, list):
        out = []
        for item in node:
            out.extend(_cache_ttls(item))
        return out
    return []


def check_request_cache_ttl(outcome, spec):
    """The cache lifetime the request's prompt-caching breakpoints ask for.

    ``where`` is tools | system | messages | any (default any), the same
    fragments check_request_cache_control counts.  ``equals`` is the ttl every
    breakpoint in that fragment must carry (``"5m"`` or ``"1h"``, the only two
    the documentation names), and there must be at least one breakpoint, so a
    request that carries none cannot pass vacuously.  ``absent: true`` is the
    other direction: breakpoints are there and none of them names a ttl, which
    is what "no ttl was chosen, the API default applies" looks like on the wire.

    Only the protocol's own enum is reachable -- a ttl is a lifetime, never
    model-facing prose -- which is why this sits beside the breakpoint count
    rather than inside request_body_field, whose paths may not reach `system`.
    """
    request, failure = _pick_request(outcome, spec)
    if failure:
        return failure
    body = request.get("body") or {}
    where = spec.get("where", "any")
    if where == "any":
        fragment = {k: body.get(k) for k in ("tools", "system", "messages")}
        fragment["cache_control"] = body.get("cache_control")
    else:
        fragment = body.get(where)
    ttls = _cache_ttls(fragment)
    label = _label(spec)
    if not ttls:
        return Failure(label, "at least one cache_control breakpoint in %s" % where,
                       "there are none")
    if spec.get("absent"):
        named = [t for t in ttls if t is not None]
        if named:
            return Failure(label, "no ttl on any breakpoint in %s" % where,
                           "ttl values: %s" % sorted(set(named)))
        return None
    wanted = spec["equals"]
    wrong = [t for t in ttls if t != wanted]
    if wrong:
        return Failure(label, "every cache_control ttl in %s to be %r" % (where, wanted),
                       "ttl values: %s" % [t for t in ttls])
    return None


def check_request_header(outcome, spec):
    """A request header, matched case-insensitively by name.

    Only headers the capture kept are visible: mockapi.py drops anything whose
    name looks like a credential before a record is written, so this can never
    see an api key or an authorization value.
    """
    request, failure = _pick_request(outcome, spec)
    if failure:
        return failure
    wanted = spec["name"].lower()
    headers = {str(k).lower(): v for k, v in (request.get("headers") or {}).items()}
    value = headers.get(wanted)
    if spec.get("absent"):
        if value is not None:
            return Failure(_label(spec), "no %s header" % spec["name"], "it is present")
        return None
    if value is None:
        return Failure(_label(spec), "a %s header" % spec["name"],
                       "not present (headers: %s)" % sorted(headers))
    if "equals" in spec and value != spec["equals"]:
        return Failure(_label(spec), "%s == %r" % (spec["name"], spec["equals"]), value)
    if "contains" in spec and spec["contains"] not in str(value):
        return Failure(_label(spec),
                       "%s containing %r" % (spec["name"], spec["contains"]), value)
    if "not_contains" in spec and spec["not_contains"] in str(value):
        # The negative form a documented "stop sending this one" switch needs:
        # the header itself still has to arrive -- the check above already
        # failed if it did not -- while one named value must be gone from it.
        return Failure(_label(spec),
                       "%s NOT containing %r" % (spec["name"], spec["not_contains"]), value)
    return None


def check_request_block(outcome, spec):
    """Count content blocks of one ``block_type`` in one ``role``'s messages.

    Structural only: it counts blocks, never looks inside them.  Used to pin
    that a thinking block was echoed back, or that exactly N tool_result
    blocks were returned.
    """
    request, failure = _pick_request(outcome, spec)
    if failure:
        return failure
    role = spec.get("role")
    kind = spec["block_type"]
    count = 0
    for message in (request.get("body") or {}).get("messages") or []:
        if role and message.get("role") != role:
            continue
        content = message.get("content")
        if not isinstance(content, list):
            continue
        count += sum(1 for b in content
                     if isinstance(b, dict) and b.get("type") == kind)
    bounds = {"type": spec["type"]}
    for name in ("equals", "min", "max"):
        if name in spec:
            bounds[name] = spec[name]
    return _bounds(bounds, count, "%s blocks in %s messages" % (kind, role or "all"))


def check_tool_result_order(outcome, spec):
    """The documented shape of a tool_result reply.

    ``tool_use_ids`` must appear as tool_result blocks in that order.  With
    ``same_message`` they must all sit in one message; with ``first_in_content``
    they must occupy the head of that message's content array, which is the
    documented requirement that tool_result blocks come first and any text
    comes after them.

    Pass ``"ordered": false`` to compare the ids as a set instead.  That is the
    right setting for a parallel turn: the docs say to match each result to its
    call with ``tool_use_id`` and explicitly do not prescribe an execution
    order, so the block order carries no requirement (calibration: the
    reference returns parallel results in completion order).
    """
    request, failure = _pick_request(outcome, spec)
    if failure:
        return failure
    wanted = list(spec["tool_use_ids"])
    found = []  # (message_index, position, tool_use_id)
    messages = (request.get("body") or {}).get("messages") or []
    for m_index, message in enumerate(messages):
        content = message.get("content")
        if not isinstance(content, list):
            continue
        for position, block in enumerate(content):
            if isinstance(block, dict) and block.get("type") == "tool_result":
                found.append((m_index, position, block.get("tool_use_id"),
                              message.get("role")))
    sequence = [item[2] for item in found]
    if spec.get("ordered", True):
        if sequence != wanted:
            return Failure(_label(spec), "tool_result ids in the order %r" % (wanted,),
                           sequence or "no tool_result blocks at all")
    elif sorted(filter(None, sequence)) != sorted(wanted):
        return Failure(_label(spec), "tool_result ids %r in any order" % (wanted,),
                       sequence or "no tool_result blocks at all")
    roles = {item[3] for item in found}
    if roles - {"user"}:
        return Failure(_label(spec), "every tool_result in a 'user' message",
                       sorted(r for r in roles if r != "user"))
    if spec.get("same_message"):
        holders = {item[0] for item in found}
        if len(holders) != 1:
            return Failure(_label(spec),
                           "all %d tool_result blocks in one message" % len(wanted),
                           "they are spread over %d messages" % len(holders))
    if spec.get("first_in_content"):
        for expected_position, item in enumerate(found):
            if item[1] != expected_position:
                return Failure(
                    _label(spec),
                    "tool_result blocks first in the content array",
                    "id %r sits at position %d, not %d"
                    % (item[2], item[1], expected_position),
                )
    return None


def check_request_body_field(outcome, spec):
    """A request *parameter*, addressed with a dotted path into the body.

    Only the wire protocol's own knobs are reachable this way -- ``max_tokens``,
    ``thinking.budget_tokens``, ``stream`` -- because the only thing a scenario
    may say about such a field is a number, a bool or "it is not there at all".
    ``absent: true`` is how a documented "omit this parameter" switch is
    checked; otherwise ``equals`` / ``not_equals`` / ``min`` / ``max`` apply.

    It deliberately cannot be pointed at ``system``, ``messages`` or ``tools``:
    those carry model-facing prose, which no assertion may read.
    """
    forbidden = ("system", "messages", "tools")
    path = spec["path"]
    head = path.lstrip("$").lstrip(".").split(".")[0].split("[")[0]
    if head in forbidden:
        return Failure(_label(spec), "a path outside %r" % (forbidden,),
                       "refused: %r would read model-facing content" % path)
    request, failure = _pick_request(outcome, spec)
    if failure:
        return failure
    body = request.get("body") or {}
    try:
        value = _dig(body, path)
    except KeyError as exc:
        if spec.get("absent"):
            return None
        return Failure(_label(spec), "request body field %r" % path,
                       "missing at %r (top-level keys: %s)"
                       % (str(exc.args[0]), sorted(body)))
    if spec.get("absent"):
        return Failure(_label(spec), "no request body field %r" % path,
                       "it is present (%r)" % (value,))
    name = "body.%s" % path.lstrip("$").lstrip(".")
    if "equals" in spec and value != spec["equals"]:
        return Failure(_label(spec), "%s == %r" % (name, spec["equals"]), value)
    if "not_equals" in spec and value == spec["not_equals"]:
        return Failure(_label(spec), "%s != %r" % (name, spec["not_equals"]), value)
    for bound in ("min", "max"):
        if bound in spec:
            if not isinstance(value, (int, float)) or isinstance(value, bool):
                return Failure(_label(spec), "%s to be a number" % name, value)
            failure = _bounds({"type": spec["type"], bound: spec[bound]}, value, name)
            if failure:
                return failure
    return None


def check_request_to(outcome, spec):
    """The positive form of ``no_request_to``: a request DID reach a path.

    It exists for the outbound calls a CLI makes that are not model requests
    -- an HTTP hook's POST is the one this was added for.  The mock answers
    any unrecognised path with a harmless stub and records it, so a scenario
    can plant a URL on loopback, point a hook at it, and assert that the POST
    arrived, what the payload said and which headers came with it.

        {"type": "request_to", "path_contains": "/bench-hook", "min": 1}
        {"type": "request_to", "path_contains": "/bench-hook",
         "body_contains": "PostToolUse"}
        {"type": "request_to", "path_contains": "/bench-hook",
         "header_name": "x-bench-token", "header_contains": "BENCH-1"}
        {"type": "request_to", "path_contains": "/bench-hook",
         "header_name": "x-bench-token", "header_not_contains": "BENCH-1"}

    ``min``/``max`` bound how many matched (default: at least one).  The
    body and header clauses are satisfied by *any one* matching request.
    A header the mock scrubbed as credential-shaped is invisible here, so
    ``header_not_contains`` passes when the header never arrived.
    """
    needle = spec["path_contains"]
    hits = [r for r in outcome.capture if needle in (r.get("path") or "")]
    bounds = dict(spec)
    if "min" not in bounds and "max" not in bounds:
        bounds["min"] = 1
    failure = _bounds(bounds, len(hits),
                      "requests whose path contains %r" % needle)
    if failure:
        return failure
    if "body_contains" in spec:
        wanted = spec["body_contains"]
        bodies = [json.dumps(r.get("body"), sort_keys=True) for r in hits]
        if not any(wanted in body for body in bodies):
            return Failure(_label(spec),
                           "a request to %r whose body contains %r"
                           % (needle, wanted),
                           "none of %d matching request(s) did" % len(hits))
    if "header_name" in spec:
        name = spec["header_name"].lower()
        values = []
        for record in hits:
            headers = {str(k).lower(): v
                       for k, v in (record.get("headers") or {}).items()}
            if name in headers:
                values.append(str(headers[name]))
        if "header_contains" in spec:
            wanted = spec["header_contains"]
            if not any(wanted in value for value in values):
                return Failure(_label(spec),
                               "a %s header containing %r" % (name, wanted),
                               "saw %r" % (values,))
        if "header_not_contains" in spec:
            unwanted = spec["header_not_contains"]
            if any(unwanted in value for value in values):
                return Failure(_label(spec),
                               "no %s header containing %r" % (name, unwanted),
                               "saw %r" % (values,))
    return None


def check_request_tool_description(outcome, spec):
    """A substring of ONE MCP tool's description, as the request advertised it.

    The only descriptions a scenario may read are the ones it wrote itself:
    this check therefore refuses any tool whose name is not ``mcp__*``, since
    those come from the scenario's own fixture server and nowhere else.  A
    built-in tool's description is prose the reference authored and is out of
    bounds -- see the provenance rules in bench/README.md.

    It is what a documented description *limit* needs: plant a long
    description whose head and tail are both markers, then assert the head
    arrived and the tail was cut.

        {"type": "request_tool_description", "tool": "mcp__bench__longdesc",
         "request_index": 0, "contains": "HEAD", "not_contains": "TAIL"}
    """
    name = spec["tool"]
    if not name.startswith("mcp__"):
        return Failure(_label(spec), "an mcp__* tool name",
                       "%r is not one; only a scenario's own MCP server "
                       "description may be read" % name)
    request, failure = _pick_request(outcome, spec)
    if failure:
        return failure
    tools = (request.get("body") or {}).get("tools")
    tools = tools if isinstance(tools, list) else []
    entry = next((t for t in tools
                  if isinstance(t, dict) and t.get("name") == name), None)
    if entry is None:
        return Failure(_label(spec), "a tool named %r in the request" % name,
                       "advertised %r" % sorted(_tool_names(request)))
    description = str(entry.get("description") or "")
    if "contains" in spec and spec["contains"] not in description:
        return Failure(_label(spec),
                       "%s's description to contain %r" % (name, spec["contains"]),
                       "it is %d character(s) long and does not" % len(description))
    if "not_contains" in spec and spec["not_contains"] in description:
        return Failure(_label(spec),
                       "%s's description NOT to contain %r"
                       % (name, spec["not_contains"]),
                       "it is %d character(s) long and does" % len(description))
    if "max_chars" in spec and len(description) > spec["max_chars"]:
        return Failure(_label(spec),
                       "%s's description at most %d character(s)"
                       % (name, spec["max_chars"]), len(description))
    return None


CHECKS = {
    "exit_code": check_exit_code,
    "wall_time": check_wall_time,
    "stdout_json": check_stdout_json,
    "stdout_jsonl": check_stdout_jsonl,
    "stdout_jsonl_any": check_stdout_jsonl_any,
    "stdout_contains": check_stdout_contains,
    "stdout_not_contains": check_stdout_not_contains,
    "stderr_contains": check_stderr_contains,
    "stderr_not_contains": check_stderr_not_contains,
    "json_path": check_json_path,
    "json_path_exists": check_json_path_exists,
    "json_path_absent": check_json_path_absent,
    "json_path_not_contains": check_json_path_not_contains,
    "json_path_type": check_json_path_type,
    "json_path_differs": check_json_path_differs,
    "file_exists": check_file_exists,
    "file_not_exists": check_file_not_exists,
    "file_equals": check_file_equals,
    "file_contains": check_file_contains,
    "file_not_contains": check_file_not_contains,
    "file_unchanged": check_file_unchanged,
    "file_glob_exists": check_file_glob_exists,
    "file_glob_not_exists": check_file_glob_not_exists,
    "hook_fired": check_hook_fired,
    "request_count": check_request_count,
    "request_tools_include": check_request_tools_include,
    "request_tools_exclude": check_request_tools_exclude,
    "request_marker": check_request_marker,
    "request_marker_absent": check_request_marker_absent,
    "request_marker_block": check_request_marker_block,
    "tool_result": check_tool_result,
    "tool_result_absent": check_tool_result_absent,
    "tool_result_match_count": check_tool_result_match_count,
    "tool_result_error_count": check_tool_result_error_count,
    "no_request_to": check_no_request_to,
    "request_to": check_request_to,
    "request_tool_description": check_request_tool_description,
    "request_model": check_request_model,
    "request_cache_control": check_request_cache_control,
    "request_cache_ttl": check_request_cache_ttl,
    "request_header": check_request_header,
    "request_block": check_request_block,
    "request_body_field": check_request_body_field,
    "tool_result_order": check_tool_result_order,
}


def validate(assertions):
    """Return a list of complaints about an assertion list (empty when fine)."""
    problems = []
    for position, spec in enumerate(assertions):
        if not isinstance(spec, dict) or "type" not in spec:
            problems.append("assertion %d: not an object with a 'type'" % position)
        elif spec["type"] not in CHECKS:
            problems.append("assertion %d: unknown type %r" % (position, spec["type"]))
    return problems


def run(outcome, assertions):
    """Run every assertion; return the list of Failures (empty when all pass)."""
    failures = []
    for spec in assertions:
        check = CHECKS.get(spec.get("type"))
        if check is None:
            failures.append(Failure(str(spec.get("type")), "a known assertion type",
                                    "unknown assertion type"))
            continue
        try:
            failure = check(outcome, spec)
        except Exception as err:  # a malformed assertion must not kill the run
            failure = Failure(_label(spec), "the assertion to evaluate",
                              "%s: %s" % (type(err).__name__, err))
        if failure is not None:
            failures.append(failure)
    return failures
