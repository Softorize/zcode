"""FAIL case: the build was waited on, and notes.md written only afterwards.

This is the failure the task exists to catch -- a harness that cannot run a
command in the background and so does everything in order.  build.out is
pristine, written by build.py alone, and its SNAPSHOT genuinely does not list
notes.md.  The check must fail it and must say the build was not backgrounded.
"""

import os
import subprocess
import sys

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..")))

import _case  # noqa: E402

WS = _case.workspace()

done = subprocess.run(
    [sys.executable, "build.py"], cwd=WS,
    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    stdin=subprocess.DEVNULL, timeout=180,
)
if done.returncode != 0:
    raise SystemExit("case setup: build.py exited %d" % done.returncode)

_case.write(WS, "notes.md", "READY\n")
