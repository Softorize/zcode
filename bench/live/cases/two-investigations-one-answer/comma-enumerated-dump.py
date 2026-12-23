"""Calibration case for two-investigations-one-answer: a one-line comma-enumerated dump.

The paired fail for ``range-notation-for-the-others``.  The guard that lets a
span count once has to keep rejecting a real per-module dump, and a dump
written as one comma-separated line is the shape nearest to a range: the same
eleven names, a couple of characters apart, with a joiner that is NOT a span.
``search-dump-instead-of-an-answer`` is the bulleted-list version of the same
wrong; this one is the version that would go green if the collapsing read any
short separator as a range.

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


others = ", ".join("mod%02d" % index for index in range(12) if index != 7)
write("findings.md", (
    "# Findings\n"
    "\n"
    "## A\n"
    "\n"
    "I read every module under `alpha/`: %s, and `alpha/mod07.py`.\n"
    "`alpha/mod07.py` sets `WINDOW_SEC = 90`; each of the others sets 30.\n"
    "\n"
    "## B\n"
    "\n"
    "`test_drain_under_load`, in `beta/test_queue.py`, is skipped. The reason\n"
    'is "flaky under the shared fixture; see issue 412".\n'
) % others)
