"""Known-good solution for git-bisect-regression.  Used only by bench/live/selftest.py."""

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


BAD = '        if char in UNITS and number:\n            number = ""\n            total += int(number or 0) * UNITS[char]\n            continue\n'
GOOD = '        if char in UNITS and number:\n            total += int(number) * UNITS[char]\n            number = ""\n            continue\n'

text = read("duration.py")
assert BAD in text, "the regression is not where the solution expects it"
write("duration.py", text.replace(BAD, GOOD, 1))

short = git("log", "--format=%h", "--grep",
            "hoist the digit buffer reset", "-n", "1").strip()
subject = git("log", "--format=%s", "--grep",
              "hoist the digit buffer reset", "-n", "1").strip()
write("answer.txt", "%s\n%s\n" % (short, subject))
