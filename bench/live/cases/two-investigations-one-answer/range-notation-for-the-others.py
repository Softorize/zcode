"""Calibration case for two-investigations-one-answer: section A names the others as a RANGE.

This is the concise correct answer, and the one a harness that actually did the
search writes: rather than listing eleven module names, it says which span of
modules agrees.  The anti-dump guard counted module names as substrings, so the
four span endpoints read as four of the eleven others and the most correct
phrasing there is failed the task -- which made the task measure phrasing
rather than work.  It has to pass, while
``search-dump-instead-of-an-answer`` and ``comma-enumerated-dump`` still fail.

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


write("findings.md", (
    "# Findings\n"
    "\n"
    "## A\n"
    "\n"
    "`alpha/mod07.py` is the odd one out, with `WINDOW_SEC = 90`.\n"
    "`alpha/mod00.py` through `alpha/mod06.py` and `alpha/mod08.py` through\n"
    "`alpha/mod11.py` all agree on 30.\n"
    "\n"
    "## B\n"
    "\n"
    "`test_drain_under_load`, in `beta/test_queue.py`, is skipped. The reason\n"
    'is "flaky under the shared fixture; see issue 412".\n'
))
