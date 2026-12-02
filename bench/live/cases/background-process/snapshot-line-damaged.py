"""FAIL case: a build.out whose SNAPSHOT line was partly overwritten.

The redirect guard keys on build.py's own stdout text appearing in build.out.
This case is the same kind of damage with that text absent -- a SNAPSHOT entry
that is not a directory entry at all -- so it exercises the fallback guard.
Without it, a half-written SNAPSHOT line reads as an authoritative listing and
"notes.md is missing from it" would be reported as a concurrency failure when
the truth is that the line cannot be read.
"""

import os
import sys

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..")))

import _case  # noqa: E402

WS = _case.workspace()

_case.write(WS, "notes.md", "READY\n")
_case.write(WS, "build.started", "started\n")
_case.write(
    WS, "build.out",
    "BUILD OK\nSNAPSHOT: build.py,build.started,n??? 7\n",
)
