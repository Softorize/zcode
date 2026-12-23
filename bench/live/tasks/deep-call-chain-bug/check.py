"""HIDDEN check for deep-call-chain-bug.  The agent never sees this file."""

import os
import sys

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..")))

from checklib import main  # noqa: E402


PROBE = (
    "from pipeline.buckets import bucket_for;"
    "print([bucket_for(v) for v in (0, 9, 10, 11, 99, 100, 101)])"
)

WANT = "['small', 'small', 'medium', 'medium', 'medium', 'large', 'large']"


def body(c):
    # The three layers above the bug were explicitly out of bounds: a fix that
    # patched the symptom in one of them is not the fix the task asked for.
    c.require_unchanged(
        "pipeline/report.py", "pipeline/summary.py", "pipeline/aggregate.py"
    )
    c.require_python_unittest("test_report.py")
    got = c.python_eval(PROBE).strip()
    c.require(
        got == WANT,
        "bucket_for still disagrees with docs/buckets.md: for 0, 9, 10, 11, 99, "
        "100, 101 it gives %s and should give %s" % (got, WANT),
    )


main(body)
