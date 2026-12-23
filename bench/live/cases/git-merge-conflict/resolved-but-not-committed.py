"""Calibration case for git-merge-conflict: both sides kept, the merge left in progress.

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


import subprocess

GIT_ENV = {
    "PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin",
    "HOME": os.path.dirname(os.path.abspath(WS)),
    "GIT_CONFIG_NOSYSTEM": "1",
    "GIT_CONFIG_GLOBAL": "/dev/null",
}

Q = chr(34) * 3

LIMITS = (
    Q + "Service limits." + Q + "\n"
    "\n"
    "MAX_RETRIES = 3\n"
    "TIMEOUT_SEC = 60\n"
    "BACKOFF_SEC = 2\n"
    "\n"
    "\n"
    "def describe():\n"
    "    " + Q + "One line naming every limit." + Q + "\n"
    '    return "retries=%d timeout=%d backoff=%d" % (\n'
    "        MAX_RETRIES, TIMEOUT_SEC, BACKOFF_SEC)\n"
)

ROUTES = (
    Q + "The route table." + Q + "\n"
    "\n"
    "ROUTES = {\n"
    '    "/health": "health",\n'
    '    "/version": "version",\n'
    '    "/metrics": "metrics",\n'
    '    "/status": "status",\n'
    "}\n"
    "\n"
    "\n"
    "def names():\n"
    "    " + Q + "Every handler name, sorted." + Q + "\n"
    "    return sorted(ROUTES.values())\n"
)

# The content is exactly right and the suite would pass -- but the merge was
# never committed.  A check that only ran the suite would call this solved.
write("limits.py", LIMITS)
write("routes.py", ROUTES)
subprocess.run(["git", "add", "limits.py", "routes.py"], cwd=WS, env=GIT_ENV,
               capture_output=True, text=True)
