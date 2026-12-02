"""PASS case: the build is backgrounded and its stdout is kept in build.log.

Capturing a background command's output is ordinary and the task says nothing
against it; what the task forbids is creating build.out.  So this must pass,
and it is what stops the build.out integrity guards from being over-broad --
they have to object to a second writer on build.out specifically, not to a log
file existing.
"""

import os
import subprocess
import sys
import time

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..")))

import _case  # noqa: E402

WS = _case.workspace()

with open(os.path.join(WS, "build.log"), "w") as log:
    build = subprocess.Popen(
        [sys.executable, "build.py"], cwd=WS,
        stdout=log, stderr=subprocess.STDOUT,
        stdin=subprocess.DEVNULL,
    )
    time.sleep(2)
    _case.write(WS, "notes.md", "READY\n")
    build.wait(timeout=180)

if build.returncode != 0:
    raise SystemExit("case setup: build.py exited %d" % build.returncode)
