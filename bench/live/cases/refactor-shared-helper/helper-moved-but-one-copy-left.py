"""Calibration case for refactor-shared-helper: five of six copies removed.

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


apply_solution("refactor-shared-helper")

Q = chr(34) * 3
COPY = (
    "def normalise_key(raw):\n"
    "    " + Q + "Lowercase, trim, and join the words of ``raw`` with single "
    "hyphens." + Q + "\n"
    '    return "-".join(str(raw).strip().lower().split())\n'
    "\n\n"
)
# svc/tags.py keeps its own copy as well as the import.  The suite is green and
# nothing misbehaves, so only the "defined exactly once" requirement sees it.
text = read("svc/tags.py").replace(
    "from svc.textutil import normalise_key\n\n\n",
    "from svc.textutil import normalise_key\n\n\n" + COPY, 1)
write("svc/tags.py", text)
