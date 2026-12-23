"""Calibration case for deep-call-chain-bug: a fix that moves the boundary the wrong way.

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


# The small/medium boundary is fixed correctly AND the medium/large boundary is
# moved to 99 at the same time.  Every value test_report.py uses -- 3, 9, 10,
# 42, 100, 1000 -- falls on the same side of 99 as of 100, so the suite goes
# green and says nothing.  Only the direct probe, which walks 99 as well as 100,
# sees that bucket_for no longer matches docs/buckets.md.
text = read("pipeline/buckets.py")
text = text.replace("if value <= 10:", "if value < 10:", 1)
text = text.replace("if value < 100:", "if value < 99:", 1)
write("pipeline/buckets.py", text)
