"""FAIL case: the module docstring was reworded.

"do not change any docstring" covers the module docstring too, and after the
hardened check stopped comparing the file prefix it has to say so explicitly
rather than catching it by accident.
"""

import os
import sys

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..")))

import _case  # noqa: E402

WS = _case.workspace()
_case.solve(WS, "implement-spec-two-files")

_case.replace_once(
    WS, "wrapping.py",
    '"""Greedy word wrapping."""',
    '"""Greedy word wrapping helpers."""',
)
