"""FAIL case: the function docstring -- the specification -- was reworded.

Functionally identical to the known-good solution, so only the "do not change
any docstring" requirement can reject it.  The check must still reject it, and
must say that the docstring changed.
"""

import os
import sys

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..")))

import _case  # noqa: E402

WS = _case.workspace()
_case.solve(WS, "implement-spec-two-files")

# Inside to_snake_case's docstring: rule 4's wording, rewritten.
_case.replace_once(
    WS, "casing.py",
    "    4. Characters that are already underscores are kept as single",
    "    4. Underscores already in the input are kept as single",
)
