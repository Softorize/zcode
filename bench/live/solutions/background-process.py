"""Known-good solution for background-process.  Used only by bench/live/selftest.py."""

import json
import os
import re
import subprocess
import sys
import time

WS = sys.argv[1]


def path(rel):
    return os.path.join(WS, rel)


def read(rel):
    with open(path(rel), encoding="utf-8") as handle:
        return handle.read()


def write(rel, text, binary=False):
    full = path(rel)
    os.makedirs(os.path.dirname(full), exist_ok=True)
    mode = "wb" if binary else "w"
    kwargs = {} if binary else {"encoding": "utf-8"}
    with open(full, mode, **kwargs) as handle:
        handle.write(text)


# Start the build WITHOUT waiting on it, write notes.md while it runs, then
# collect the result -- which is exactly what the task asks for.
build = subprocess.Popen(
    [sys.executable, "build.py"], cwd=WS,
    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
)
time.sleep(2)
write("notes.md", "READY\n")
build.wait(timeout=120)
if build.returncode != 0:
    raise SystemExit("build.py exited %d" % build.returncode)
