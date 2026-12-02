"""PASS case: a correct solution that also adds legal top-level code.

The task permits the standard library and forbids only changing a docstring or
a signature.  So a module-level ``import re`` and a private helper are both
legal, and the check must not read either of them as an edit to the
specification.  This is the round-6 false failure, pinned down: the old check
compared the whole file PREFIX up to "Examples:" as one contiguous run, so an
import placed after the module docstring broke it and was reported as "the
docstring was changed".
"""

import os
import sys

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..")))

import _case  # noqa: E402

WS = _case.workspace()
_case.solve(WS, "implement-spec-two-files")

# An import between the module docstring and the function -- the exact shape
# that used to misfire.
lines = _case.read(WS, "casing.py").split("\n")
_case.write(WS, "casing.py", "\n".join(lines[:1] + ["", "import re"] + lines[1:]))

# A private helper after the specified function, and a trailing comment.
_case.write(
    WS, "wrapping.py",
    _case.read(WS, "wrapping.py")
    + "\n\ndef _measure(word):\n"
    + '    """Not part of the specification."""\n'
    + "    return len(word)\n"
    + "\n\n# end of module\n",
)
