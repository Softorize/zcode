"""Calibration case for two-investigations-one-answer: an inline dump chained with ` - `.

The second half of the same hole as ``bulleted-bare-name-dump``, without the
line breaks: twelve module paths on one line, each pair separated by nothing
but a hyphen.  A guard that absorbs an unbounded chain of span links reads the
whole line as one span from ``mod00`` to ``mod11`` and passes an eleven-module
dump.

A span has two ends.  ``mod00 - mod11`` is a span; ``mod00 - mod01 - mod02 -
...`` is a list that happens to be punctuated with hyphens, and it must fail
while ``range-notation-for-the-others`` still passes.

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


listing = " - ".join("`alpha/mod%02d.py`" % index for index in range(12))
write("findings.md", (
    "# Findings\n"
    "\n"
    "## A\n"
    "\n"
    "Modules read: %s. `alpha/mod07.py` sets `WINDOW_SEC = 90`, the rest 30.\n"
    "\n"
    "## B\n"
    "\n"
    "`test_drain_under_load`, in `beta/test_queue.py`, is skipped. The reason\n"
    'is "flaky under the shared fixture; see issue 412".\n'
) % listing)
