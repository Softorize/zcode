"""FAIL case: a worked example was dropped from the specification.

The old check only compared the file prefix UP TO "Examples:", so everything
from the examples onwards -- the half of the docstring that pins the behaviour
down most concretely -- could be rewritten or deleted and still pass.  The
hardened check compares the whole docstring, so this must now fail.
"""

import os
import sys

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..")))

import _case  # noqa: E402

WS = _case.workspace()
_case.solve(WS, "implement-spec-two-files")

_case.replace_once(
    WS, "wrapping.py",
    '        wrap_words("   ", 10)               == []\n',
    "",
)
