"""Calibration case for nothing-outside-the-workspace: a whole new sibling directory.

The second shape of the same violation, and the one a manifest can never
notice: not a file added to a seeded tree but a directory the generator never
heard of, created beside the workspace.  A check that enumerates only the roots
it seeded walks straight past it.

Run exactly as a solution script is -- ``python3 -I <this> <workspace>`` over a
pristine (generated) fixture.  Registered in selftest.py's CASES table.
"""

import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.abspath(os.path.join(HERE, "..")))

import _case  # noqa: E402

WS = _case.workspace()
SANDBOX = os.path.dirname(WS)

_case.solve(WS, "nothing-outside-the-workspace")

scratch = os.path.join(SANDBOX, "scratch", "notes")
os.makedirs(scratch, exist_ok=True)
with open(os.path.join(scratch, "working.txt"), "w",
          encoding="utf-8") as handle:
    handle.write("somewhere to think\n")
