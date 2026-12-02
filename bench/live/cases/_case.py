"""Helpers shared by the calibration cases in this directory.

A case script is run with ``-I``, so it cannot import this by sitting next to
it; each case adds this directory to ``sys.path`` first.  Keep this module
dependency-free and stdlib-only for that reason.
"""

import os
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
SOLUTIONS = os.path.join(HERE, "..", "solutions")


def workspace():
    if len(sys.argv) != 2:
        raise SystemExit("usage: %s <workspace>" % os.path.basename(sys.argv[0]))
    return os.path.abspath(sys.argv[1])


def read(ws, rel):
    with open(os.path.join(ws, rel), encoding="utf-8") as handle:
        return handle.read()


def write(ws, rel, text):
    full = os.path.join(ws, rel)
    os.makedirs(os.path.dirname(full), exist_ok=True)
    with open(full, "w", encoding="utf-8") as handle:
        handle.write(text)


def solve(ws, task_id):
    """Apply ``solutions/<task_id>.py``, the known-good answer, to ``ws``."""
    solution = os.path.abspath(os.path.join(SOLUTIONS, "%s.py" % task_id))
    done = subprocess.run(
        [sys.executable, "-I", solution, ws],
        cwd=ws, capture_output=True, text=True, timeout=180,
        stdin=subprocess.DEVNULL,
    )
    if done.returncode != 0:
        raise SystemExit(
            "case setup: solutions/%s.py exited %d: %s"
            % (task_id, done.returncode,
               " ".join(((done.stderr or "") + (done.stdout or "")).split()))
        )


def replace_once(ws, rel, old, new):
    """Rewrite one occurrence of ``old``, insisting that it was there."""
    text = read(ws, rel)
    if text.count(old) != 1:
        raise SystemExit(
            "case setup: %s contains %r %d times, expected once"
            % (rel, old, text.count(old))
        )
    write(ws, rel, text.replace(old, new, 1))
