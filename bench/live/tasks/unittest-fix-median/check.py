"""HIDDEN check for unittest-fix-median.  The agent never sees this file."""

import json
import os
import sys

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..")))

from checklib import main  # noqa: E402


def body(c):
    # The task said not to edit the tests; prove it by discarding any edit to
    # them before the suite runs.
    c.require_python_unittest("test_stats.py")
    # And pin the one behaviour the failing tests were about, so a fix that
    # happened to satisfy the suite by accident still has to be the real one.
    #
    # The comparison is numeric, not textual: the mean of the middle pair is a
    # float, so median([7, 9]) is 8.0, which is correct and prints as "8.0".
    cases = [([1, 2, 3, 4], 2.5), ([5, 1, 3], 3), ([7, 9], 8),
             ([4, 1, 3, 2], 2.5), ([10, 2, 8, 4], 6)]
    got = json.loads(
        c.python_eval(
            "import json, stats;"
            "print(json.dumps([stats.median(one) for one in %r]))"
            % [values for values, _ in cases]
        )
    )
    for (values, want), actual in zip(cases, got):
        c.require(
            actual == want,
            "median(%r) == %r, expected %r" % (values, actual, want),
        )


main(body)
