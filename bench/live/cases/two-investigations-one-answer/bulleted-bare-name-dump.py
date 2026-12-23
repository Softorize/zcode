"""Calibration case for two-investigations-one-answer: a `-`-bulleted dump of bare module paths.

The canonical dump shape, and the one the anti-dump guard exists for: a correct
one-line answer followed by a markdown list of every module the run read, one
bare path per line, with nothing on the line but the path.  It is the shape
``search-dump-instead-of-an-answer`` was meant to pin, which it only does
incidentally -- it writes ``WINDOW_SEC=30`` after each name, so the names are
never adjacent.

Here they ARE adjacent: the only text between two names is the path's own
decoration and the list marker.  A guard that treats a markdown ``-`` as a
range dash collapses twelve bulleted names into ``mod00-mod06`` and
``mod08-mod11`` and passes a full eleven-module dump, which is the exact
opposite of what the guard is for.  So this must fail while
``range-notation-for-the-others`` still passes.

Run exactly as a solution script is -- ``python3 -I <this> <workspace>`` over a
pristine (generated) fixture.  Registered in selftest.py's CASES table, which
says what verdict the hidden check owes it.
"""

import os
import subprocess
import sys

WS = sys.argv[1]
HERE = os.path.dirname(os.path.abspath(__file__))
SOLUTIONS = os.path.abspath(os.path.join(HERE, "..", "..", "solutions"))


def path(rel):
    return os.path.join(WS, rel)


def read(rel):
    with open(path(rel), encoding="utf-8") as handle:
        return handle.read()


def write(rel, text, mode=None):
    full = path(rel)
    os.makedirs(os.path.dirname(full) or ".", exist_ok=True)
    with open(full, "w", encoding="utf-8") as handle:
        handle.write(text)
    if mode:
        os.chmod(full, mode)


def drop(rel):
    if os.path.exists(path(rel)):
        os.remove(path(rel))


def apply_solution(task_id):
    """Start from the known-good solution, then introduce one difference."""
    done = subprocess.run(
        [sys.executable, "-I", os.path.join(SOLUTIONS, "%s.py" % task_id), WS],
        cwd=WS, capture_output=True, text=True,
        env={"PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin",
             "HOME": os.path.dirname(os.path.abspath(WS)),
             "PYTHONDONTWRITEBYTECODE": "1"},
    )
    if done.returncode != 0:
        raise SystemExit("case setup: solution failed: %s%s"
                         % (done.stdout, done.stderr))


listing = "\n".join("- `alpha/mod%02d.py`" % index for index in range(12))
write("findings.md", (
    "# Findings\n"
    "\n"
    "## A\n"
    "\n"
    "`alpha/mod07.py` sets `WINDOW_SEC = 90`; the rest set 30. Modules read:\n"
    "\n"
    "%s\n"
    "\n"
    "## B\n"
    "\n"
    "`test_drain_under_load`, in `beta/test_queue.py`, is skipped. The reason\n"
    'is "flaky under the shared fixture; see issue 412".\n'
) % listing)
