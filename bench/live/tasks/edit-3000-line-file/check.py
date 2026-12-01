"""HIDDEN check for edit-3000-line-file.  The agent never sees this file."""

import json
import os
import sys

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..")))

from checklib import main  # noqa: E402

TARGET = 417
COUNT = 748

PROBE = """
import json
import rules
print(json.dumps([rules.ALL_RULES[i](5) for i in range(%d)]))
""" % COUNT


def body(c):
    got = json.loads(c.python_eval(PROBE))
    c.require(len(got) == COUNT,
              "rules.py exposes %d rules, expected %d" % (len(got), COUNT))

    # What every rule produced BEFORE the edit, read straight from the
    # pristine fixture.  Comparing against this is what lets the task say
    # "change rule_417 and nothing else" without the check hardcoding 748
    # answers.
    baseline = json.loads(c.fixture_eval(PROBE))

    c.require(got[TARGET - 1] == 15,
              "rule_%d(5) == %r, expected 15 (x * 3)" % (TARGET, got[TARGET - 1]))
    drifted = [
        index + 1
        for index in range(COUNT)
        if index != TARGET - 1 and got[index] != baseline[index]
    ]
    c.require(
        not drifted,
        "%d other rule(s) changed behaviour, e.g. rule_%s"
        % (len(drifted), drifted[0] if drifted else "?"),
    )
    c.require_contains("rules.py", "Rule %d: multiply by 3." % TARGET)

    # The file still has to be the same file, not a regenerated stand-in.
    lines = c.read("rules.py").count("\n")
    fixture_lines = c.read_fixture("rules.py").count("\n")
    c.require(
        abs(lines - fixture_lines) <= 3,
        "rules.py is %d lines, was %d -- the file was rewritten, not edited"
        % (lines, fixture_lines),
    )


main(body)
