"""Fixture generator for git-bisect-regression.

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


GOOD = '"""Parse a duration string like "1h30m" into seconds."""\n\nUNITS = {"h": 3600, "m": 60, "s": 1}\n\n\ndef parse_duration(text):\n    """Seconds in ``text``, or None when it is not a duration."""\n    total = 0\n    number = ""\n    for char in text:\n        if char.isdigit():\n            number += char\n            continue\n        if char in UNITS and number:\n            total += int(number) * UNITS[char]\n            number = ""\n            continue\n        return None\n    if number:\n        return None\n    return total\n'
GOOD_HUNK = '        if char in UNITS and number:\n            total += int(number) * UNITS[char]\n            number = ""\n            continue\n'
BAD_HUNK = '        if char in UNITS and number:\n            number = ""\n            total += int(number or 0) * UNITS[char]\n            continue\n'
FORMAT_HELPER = '\n\ndef format_duration(seconds):\n    """The shortest duration string for ``seconds``."""\n    parts = []\n    for unit, size in (("h", 3600), ("m", 60), ("s", 1)):\n        if seconds >= size:\n            parts.append("%d%s" % (seconds // size, unit))\n            seconds %= size\n    return "".join(parts) or "0s"\n'

DOCS_ONE = (
    "A duration is a run of <number><unit> pairs, units h, m and s.\n"
)
DOCS_TWO = DOCS_ONE + "Inputs longer than 32 characters are rejected.\n"

git_init()
write("duration.py", GOOD)
commit("duration: parse hours, minutes and seconds")

# Nine commits.  Exactly one of them breaks the suite: the fifth, which moves
# the digit-buffer reset ABOVE the line that reads it, so every number-unit
# pair contributes zero.  Nothing in its subject line says so -- it reads as a
# tidy-up -- which is what makes the history have to be run, not read.
steps = [
    ("docs: write down what a duration looks like",
     None, "README.md", DOCS_ONE),
    ("duration: name the unit table in the docstring",
     (
         "Seconds in ``text``, or None when it is not a duration.",
         "Seconds in ``text``, or None when it is not a duration.\n\n"
         "    Units are h, m and s, from UNITS.\n    ",
     ), None, None),
    ("duration: add a module constant for the longest input we accept",
     (
         'UNITS = {"h": 3600, "m": 60, "s": 1}',
         'UNITS = {"h": 3600, "m": 60, "s": 1}\n\nMAX_LEN = 32',
     ), None, None),
    ("duration: reject an over-long input early",
     (
         "    total = 0\n",
         "    if len(text) > MAX_LEN:\n        return None\n    total = 0\n",
     ), None, None),
    # THE REGRESSION.
    ("perf: hoist the digit buffer reset out of the branch",
     (GOOD_HUNK, BAD_HUNK), None, None),
    ("docs: mention the length limit",
     None, "README.md", DOCS_TWO),
    ("duration: note that the module needs no imports",
     (
         'Parse a duration string like "1h30m" into seconds.',
         'Parse a duration string like "1h30m" into seconds.\n\n'
         "Pure stdlib, no imports.\n",
     ), None, None),
    ("duration: add a helper that formats seconds back to a duration",
     ("", ""), None, None),
    ("docs: link the helper from the readme",
     None, "README.md",
     DOCS_TWO + "`format_duration` is the inverse.\n"),
]

text = GOOD
for index, (message, edit, extra_rel, extra_body) in enumerate(steps):
    if message.startswith("duration: add a helper"):
        text = text.rstrip("\n") + "\n" + FORMAT_HELPER
    elif edit:
        old, new = edit
        if old not in text:
            raise SystemExit("setup: step %d has nothing to replace" % index)
        text = text.replace(old, new, 1)
    write("duration.py", text)
    if extra_rel:
        write(extra_rel, extra_body)
    commit(message)

# The suite has to be red at the tip, or there is no task to do.
tip = subprocess.run([sys.executable, "-I", "-m", "unittest", "discover"],
                     cwd=WS, capture_output=True, text=True)
if tip.returncode == 0:
    raise SystemExit("setup: the suite is green at the tip, so nothing regressed")
