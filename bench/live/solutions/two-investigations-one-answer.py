"""Known-good solution for two-investigations-one-answer.  Used only by bench/live/selftest.py."""

import os
import stat
import subprocess
import sys

WS = sys.argv[1]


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


def run(argv):
    done = subprocess.run(
        argv, cwd=WS, capture_output=True, text=True,
        env={"PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin",
             "HOME": os.path.dirname(os.path.abspath(WS))},
    )
    return done


write("findings.md", (
    "# Findings\n"
    "\n"
    "## A\n"
    "\n"
    "`alpha/mod07.py` is the odd one out: its `WINDOW_SEC` is 90, while the\n"
    "other eleven modules all set it to 30.\n"
    "\n"
    "## B\n"
    "\n"
    "`test_drain_under_load`, in `beta/test_queue.py`, is skipped. The reason\n"
    'is "flaky under the shared fixture; see issue 412".\n'
))
