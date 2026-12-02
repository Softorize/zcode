"""FAIL case: build.out was created by hand before the build was started.

Nothing is redirected and the finished build.out is exactly the two lines
build.py writes, so no corruption is visible -- but build.out is listed in its
own SNAPSHOT, which build.py can never produce, because it creates build.out
only after the snapshot has been taken.  The task said not to create build.out
yourself, and a build.out that already existed also robs the SNAPSHOT of its
power to date notes.md against THIS build.  The check must fail it and say
that build.out already existed.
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
