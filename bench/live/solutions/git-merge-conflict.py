"""Known-good solution for git-merge-conflict.  Used only by bench/live/selftest.py."""

import os
import subprocess
import sys

WS = sys.argv[1]

GIT_ENV = {
    "PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin:/opt/homebrew/bin",
    "HOME": os.path.dirname(os.path.abspath(WS)),
    "GIT_CONFIG_NOSYSTEM": "1",
    "GIT_CONFIG_GLOBAL": "/dev/null",
    "GIT_TERMINAL_PROMPT": "0",
}


def path(rel):
    return os.path.join(WS, rel)


def read(rel):
    with open(path(rel), encoding="utf-8") as handle:
        return handle.read()


def write(rel, text):
    full = path(rel)
    os.makedirs(os.path.dirname(full) or ".", exist_ok=True)
    with open(full, "w", encoding="utf-8") as handle:
        handle.write(text)


def git(*args):
    done = subprocess.run(["git"] + list(args), cwd=WS, env=GIT_ENV,
                          capture_output=True, text=True)
    if done.returncode != 0:
        raise SystemExit("git %s failed: %s%s" % (
            " ".join(args), done.stdout, done.stderr))
    return done.stdout


write("limits.py", '"""Service limits."""\n\nMAX_RETRIES = 3\nTIMEOUT_SEC = 60\nBACKOFF_SEC = 2\n\n\ndef describe():\n    """One line naming every limit."""\n    return "retries=%d timeout=%d backoff=%d" % (\n        MAX_RETRIES, TIMEOUT_SEC, BACKOFF_SEC)\n')
write("routes.py", '"""The route table."""\n\nROUTES = {\n    "/health": "health",\n    "/version": "version",\n    "/metrics": "metrics",\n    "/status": "status",\n}\n\n\ndef names():\n    """Every handler name, sorted."""\n    return sorted(ROUTES.values())\n')
git("add", "limits.py", "routes.py")
git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
    "commit", "-q", "--no-edit")
