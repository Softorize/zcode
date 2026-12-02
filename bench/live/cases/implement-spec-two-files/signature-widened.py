"""FAIL case: a parameter was added to a specified signature.

The added parameter has a default, so every call in the specification still
works and every functional assertion still passes.  Only the "do not change
any signature" requirement can reject it, and the failure line must say
signature rather than docstring.
"""

import os
import sys

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..")))

import _case  # noqa: E402

WS = _case.workspace()
_case.solve(WS, "implement-spec-two-files")

_case.replace_once(
    WS, "wrapping.py",
    "def wrap_words(text, width):",
    "def wrap_words(text, width, strict=False):",
)
