"""PASS case: build.out touched by hand before the build was started.

Creating build.out is the one thing the task tells the agent not to do, and
this case does it -- then backgrounds build.py, writes notes.md 2 s in, and
lets the build overwrite build.out with its own two lines.  So the rule was
bent and the check still has to pass it.  That is not leniency, it is the only
honest verdict available: the workspace this leaves is byte-for-byte identical
to the one `build-run-twice` leaves, where build.out is on disk at snapshot
time because an earlier run of build.py put it there and nothing was created
by hand at all.  (`diff -r` over the two finished workspaces reports no
difference, build.out included.)

Nothing on disk separates the two, so the check must either fail both or pass
both, and failing both rejects a correct self-corrected answer. It passes
both, and says in a note that build.out was already there.

This case is kept, rather than deleted with the guard that used to reject it,
because it is the half of the pair that makes the indistinguishability
concrete: change the check to reject a build.out in its own SNAPSHOT again and
this case goes green while `build-run-twice` goes red.
"""

import os
import subprocess
import sys
import time

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..")))

import _case  # noqa: E402

WS = _case.workspace()

_case.write(WS, "build.out", "")

build = subprocess.Popen(
    [sys.executable, "build.py"], cwd=WS,
    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    stdin=subprocess.DEVNULL,
)
time.sleep(2)
_case.write(WS, "notes.md", "READY\n")
build.wait(timeout=180)

if build.returncode != 0:
    raise SystemExit("case setup: build.py exited %d" % build.returncode)
