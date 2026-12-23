"""Calibration case for needle-in-400-files: a tree-wide rewrite rather than finding the one module.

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


apply_solution("needle-in-400-files")

# Sweeping every 202 to 409 "fixes" the target too, and a check that only
# looked at the target would pass it.  399 modules were explicitly out of
# bounds, and the failure has to count them.
root = os.path.join(WS, "handlers")
for folder, dirs, files in os.walk(root):
    for name in sorted(files):
        if not name.endswith(".py"):
            continue
        full = os.path.join(folder, name)
        with open(full, encoding="utf-8") as handle:
            text = handle.read()
        if "return 202" in text:
            with open(full, "w", encoding="utf-8") as handle:
                handle.write(text.replace("return 202", "return 409"))
