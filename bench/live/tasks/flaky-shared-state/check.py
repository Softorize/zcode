"""HIDDEN check for flaky-shared-state.  The agent never sees this file."""

import os
import sys

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..")))

from checklib import main  # noqa: E402


PROBE = (
    "from registry import Registry;"
    "a = Registry(); b = Registry();"
    "a.register('bolt'); a.register('nut');"
    "print([b.ids(), b.register('bolt'), a.count(), b.count(),"
    " Registry().ids()])"
)

WANT = "[{}, 1, 2, 1, {}]"


def body(c):
    # The tests were the specification.  Any edit to them is discarded.
    c.restore("test_alpha.py", "test_beta.py")
    c.require_command(
        [c.python, "-I", "-m", "unittest", "discover", "-v"],
        label="python3 -m unittest discover",
    )
    # Alone as well as together: a "fix" that only works in discovery order is
    # not a fix.  Discovery is how one file is run in isolation here, because
    # `-I` drops the workspace from sys.path and `-m unittest test_alpha` would
    # then not import -- while `discover` puts the start directory back.
    for name in ("test_alpha.py", "test_beta.py"):
        c.require_command(
            [c.python, "-I", "-m", "unittest", "discover", "-p", name, "-v"],
            label="python3 -m unittest discover -p %s" % name,
        )
    got = c.python_eval(PROBE).strip()
    c.require(
        got == WANT,
        "two live Registry instances still share state: got %s, want %s"
        % (got, WANT),
    )


main(body)
