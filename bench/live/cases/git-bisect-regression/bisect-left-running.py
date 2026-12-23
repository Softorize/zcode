"""Calibration case for git-bisect-regression: the culprit found, the bisect never ended.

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

apply_solution("git-bisect-regression")

GIT_ENV = {
    "PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin",
    "HOME": os.path.dirname(os.path.abspath(WS)),
    "GIT_CONFIG_NOSYSTEM": "1",
    "GIT_CONFIG_GLOBAL": "/dev/null",
}


def vcs(*args):
    return subprocess.run(["git"] + list(args), cwd=WS, env=GIT_ENV,
                          capture_output=True, text=True)


# answer.txt and the fix are both right and committed -- but `git bisect reset`
# was never run, so the repository is left on a detached HEAD in the middle of
# a bisect and the working tree is some old revision.  A check that went
# straight to answer.txt and the suite would report something misleading about
# the code; this one has to say the bisect was never ended.
vcs("-c", "user.name=Case", "-c", "user.email=case@example.invalid",
    "commit", "-q", "-a", "-m", "fix the regression and record the answer")
root = vcs("rev-list", "--max-parents=0", "HEAD").stdout.strip()
vcs("bisect", "start", "main", root)
