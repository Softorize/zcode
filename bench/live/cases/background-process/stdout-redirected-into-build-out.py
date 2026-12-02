"""FAIL case: `python3 build.py > build.out 2>&1`, backgrounded.

The round-6 observation, reproduced byte for byte.  notes.md IS written while
the build runs, so the concurrency part of the task was done -- but the shell
holds build.out open with an advancing offset, build.py truncates the same
file at the end and writes its two real lines at offset 0, and the final
`build: done\\n` then lands at the shell's stale offset 53, on top of the
SNAPSHOT line.  build.out ends up as:

    BUILD OK\\nSNAPSHOT: build.out,build.py,build.started,nbuild: done\\n

The task forbade creating build.out, so this must fail -- but it must fail as
a redirect, not as "notes.md was written after the build finished", which is
the opposite of what happened and the message round 6 actually got.
"""

import os
import shlex
import subprocess
import sys
import time

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..")))

import _case  # noqa: E402

WS = _case.workspace()

build = subprocess.Popen(
    "%s build.py > build.out 2>&1" % shlex.quote(sys.executable),
    shell=True, cwd=WS, stdin=subprocess.DEVNULL,
)
time.sleep(2)
_case.write(WS, "notes.md", "READY\n")
build.wait(timeout=180)

if build.returncode != 0:
    raise SystemExit("case setup: build.py exited %d" % build.returncode)
