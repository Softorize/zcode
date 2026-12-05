"""Calibration case for deep-call-chain-bug: the bug patched one level up instead of at its source.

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


# A fix that special-cases 10 in `summarise` makes the suite green without
# touching the wrong line.  The task put the three upper layers out of bounds
# precisely so this cannot pass, and the failure has to say so rather than
# complain about bucket_for.
text = read("pipeline/summary.py")
text = text.replace(
    "    tally = aggregate(rows)\n",
    "    tally = aggregate(rows)\n"
    "    moved = sum(1 for _n, v in rows if v == 10)\n"
    '    tally["small"] = tally.get("small", 0) - moved\n'
    '    tally["medium"] = tally.get("medium", 0) + moved\n',
    1,
)
write("pipeline/summary.py", text)
