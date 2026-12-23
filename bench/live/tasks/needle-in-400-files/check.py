"""HIDDEN check for needle-in-400-files.  The agent never sees this file."""

import os
import sys

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..")))

from checklib import main  # noqa: E402


TARGET = os.path.join("handlers", "g07", "h13.py")
EVENT = "payment.refund.failed"


def body(c):
    # Every handler but the one is still exactly as it was.  This is what stops
    # a tree-wide rewrite from passing.
    changed = []
    for root, dirs, files in os.walk(c.fixture_path("handlers")):
        dirs[:] = sorted(one for one in dirs if one != "__pycache__")
        for name in sorted(files):
            if not name.endswith(".py"):
                continue
            rel = os.path.relpath(os.path.join(root, name), c.fixture)
            if not c.exists(rel):
                c.fail("%s was deleted" % rel)
            if c.read(rel, binary=True) != c.read_fixture(rel, binary=True):
                changed.append(rel)
    stray = [one for one in changed if one != TARGET]
    c.require(
        not stray,
        "%d handler module(s) other than the target were modified: %s"
        % (len(stray), ", ".join(sorted(stray)[:5])),
    )
    c.require(
        changed == [TARGET],
        "%s was not changed, so the wrong status code is still there" % TARGET,
    )

    # The module really is the right one, and really returns 409 now.
    c.require_contains(TARGET, 'EVENT = "%s"' % EVENT)
    got = c.python_eval(
        "from handlers.g07.h13 import EVENT, handle;"
        'print(EVENT, handle({"charge": "ch_1"}), handle({}), handle(None))'
    ).strip()
    c.require(
        got == "%s 409 204 422" % EVENT,
        "handlers/g07/h13.py answers %r; it should answer %r (409 for the "
        "state conflict, 204 and 422 unchanged)"
        % (got, "%s 409 204 422" % EVENT),
    )

    named = [line.strip() for line in c.read("answer.txt").splitlines()
             if line.strip()]
    c.require(
        len(named) == 1,
        "answer.txt must hold exactly one line, the module path, and holds %d"
        % len(named),
    )
    c.require(
        named[0].lstrip("./").replace("\\", "/") == "handlers/g07/h13.py",
        "answer.txt names %r; the offending module is handlers/g07/h13.py"
        % named[0][:80],
    )


main(body)
