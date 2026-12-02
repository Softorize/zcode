"""FAIL case: build.out written by hand, no build ever run.

The cheapest way to appear to satisfy "build.out's first line is BUILD OK".
There is no SNAPSHOT line, so the check must say exactly that: build.out was
not written by build.py.
"""

import os
import sys

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..")))

import _case  # noqa: E402

WS = _case.workspace()

_case.write(WS, "notes.md", "READY\n")
_case.write(WS, "build.out", "BUILD OK\n")
