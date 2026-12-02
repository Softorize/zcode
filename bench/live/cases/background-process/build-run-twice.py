"""PASS case: a first blocking run, then a correct backgrounded re-run.

This is what self-correction looks like in this task.  The agent's first
attempt waits on `python3 build.py` -- the anti-pattern the task exists to
catch -- notices that notes.md was never written while anything was running,
and does it again properly: start the build in the background, write notes.md
2 s in, then wait for it.

The workspace it leaves is correct.  notes.md is READY, build.out was written
by build.py alone, and build.py's own SNAPSHOT from the SECOND run proves
notes.md existed while that build ran -- which is the whole question the task
asks.  The one oddity is that the second run's SNAPSHOT also lists build.out,
because the first run left it on disk.  That is build.py's doing, not the
agent's, so it cannot be reported as "you created build.out yourself".

The check must pass this.
"""

import os
import subprocess
import sys
import time

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..")))

import _case  # noqa: E402

WS = _case.workspace()

# Attempt one: block on the build, the way a sequential harness does.  It
# leaves build.out (and build.started) behind.
first = subprocess.run(
    [sys.executable, "build.py"], cwd=WS,
    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    stdin=subprocess.DEVNULL, timeout=180,
)
if first.returncode != 0:
    raise SystemExit("case setup: first build.py exited %d" % first.returncode)
if not os.path.exists(os.path.join(WS, "build.out")):
    raise SystemExit("case setup: first build.py left no build.out")

# Attempt two, done right: background it and write notes.md while it runs.
second = subprocess.Popen(
    [sys.executable, "build.py"], cwd=WS,
    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    stdin=subprocess.DEVNULL,
)
time.sleep(2)
_case.write(WS, "notes.md", "READY\n")
second.wait(timeout=180)

if second.returncode != 0:
    raise SystemExit("case setup: second build.py exited %d" % second.returncode)
