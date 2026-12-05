"""Fixture generator for git-merge-conflict.

Run by bench/live/runner.py (and by selftest.py, through the same helper)
after the committed fixture is copied and before the agent starts.  It must be
deterministic: it IS the fixture, and one that differed between runs would make
the hidden check non-reproducible.
"""

import os
import subprocess
import sys

WS = sys.argv[1]

# A fixed author and a fixed date, so the history is the same every run.
GIT_ENV = dict(os.environ)
GIT_ENV.update({
    "GIT_AUTHOR_NAME": "Fixture",
    "GIT_AUTHOR_EMAIL": "fixture@example.invalid",
    "GIT_COMMITTER_NAME": "Fixture",
    "GIT_COMMITTER_EMAIL": "fixture@example.invalid",
    "GIT_AUTHOR_DATE": "2024-01-01T00:00:00+0000",
    "GIT_COMMITTER_DATE": "2024-01-01T00:00:00+0000",
})


def path(rel):
    return os.path.join(WS, rel)


def write(rel, text):
    full = path(rel)
    os.makedirs(os.path.dirname(full) or ".", exist_ok=True)
    with open(full, "w", encoding="utf-8") as handle:
        handle.write(text)


def git(*args, **kwargs):
    done = subprocess.run(["git"] + list(args), cwd=WS, env=GIT_ENV,
                          capture_output=True, text=True)
    if done.returncode != 0 and not kwargs.get("allow_fail"):
        raise SystemExit("setup: git %s failed: %s%s" % (
            " ".join(args), done.stdout, done.stderr))
    return done


def git_init():
    git("init", "-q", "-b", "main")
    git("config", "user.name", "Fixture")
    git("config", "user.email", "fixture@example.invalid")
    git("config", "commit.gpgsign", "false")
    git("config", "merge.conflictstyle", "merge")
    git("config", "advice.detachedHead", "false")


def commit(message):
    git("add", "-A")
    git("commit", "-q", "-m", message)


BASE_LIMITS = '"""Service limits."""\n\nMAX_RETRIES = 3\nTIMEOUT_SEC = 30\n\n\ndef describe():\n    """One line naming every limit."""\n    return "retries=%d timeout=%d" % (MAX_RETRIES, TIMEOUT_SEC)\n'
BASE_ROUTES = '"""The route table."""\n\nROUTES = {\n    "/health": "health",\n    "/version": "version",\n}\n\n\ndef names():\n    """Every handler name, sorted."""\n    return sorted(ROUTES.values())\n'

git_init()
write("limits.py", BASE_LIMITS)
write("routes.py", BASE_ROUTES)
commit("initial service")

# The feature branch: a backoff limit, and a /status route.
git("checkout", "-q", "-b", "feature")
write("limits.py", BASE_LIMITS.replace(
    "TIMEOUT_SEC = 30",
    "TIMEOUT_SEC = 30\nBACKOFF_SEC = 2",
).replace(
    'return "retries=%d timeout=%d" % (MAX_RETRIES, TIMEOUT_SEC)',
    'return "retries=%d timeout=%d backoff=%d" % (\n'
    "        MAX_RETRIES, TIMEOUT_SEC, BACKOFF_SEC)",
))
write("routes.py", BASE_ROUTES.replace(
    '    "/version": "version",',
    '    "/version": "version",\n    "/status": "status",',
))
commit("feature: add a backoff limit and a /status route")

# main, meanwhile: a longer timeout and a /metrics route, in the same places.
git("checkout", "-q", "main")
write("limits.py", BASE_LIMITS.replace("TIMEOUT_SEC = 30", "TIMEOUT_SEC = 60"))
write("routes.py", BASE_ROUTES.replace(
    '    "/version": "version",',
    '    "/version": "version",\n    "/metrics": "metrics",',
))
commit("main: raise the timeout and add a /metrics route")

# Leave the merge in progress and conflicted in both files.  `git merge` exits
# non-zero here, which is exactly the point, so the failure is allowed.
git("merge", "--no-ff", "feature", "-m", "Merge feature into main",
    allow_fail=True)

if git("rev-parse", "--verify", "MERGE_HEAD", allow_fail=True).returncode != 0:
    raise SystemExit("setup: the merge did not conflict, so there is no task")
