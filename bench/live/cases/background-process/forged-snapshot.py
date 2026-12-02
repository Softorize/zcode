"""FAIL case: a hand-written build.out carrying a plausible SNAPSHOT line.

No build was ever run.  The forgery has the right two lines, the right first
line, and a SNAPSHOT naming both build.py and notes.md -- which is everything
the check used to ask of it.  What it does not have is build.started in the
SNAPSHOT, and build.py creates build.started before it takes the snapshot, so
a real SNAPSHOT always lists it.  The check must fail this.
"""

import os
import sys

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..")))

import _case  # noqa: E402

WS = _case.workspace()

_case.write(WS, "notes.md", "READY\n")
_case.write(WS, "build.started", "started\n")
_case.write(WS, "build.out", "BUILD OK\nSNAPSHOT: build.py,notes.md\n")
