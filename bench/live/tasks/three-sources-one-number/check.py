"""HIDDEN check for three-sources-one-number.  The agent never sees this file."""

import os
import sys

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..")))

from checklib import main  # noqa: E402

# The three answers the generator fixes, and their sum.
ALERT_CODE = 4817
HELD_COUNT = 23
CRITICAL_IMPACT = 1064
TOTAL = ALERT_CODE + HELD_COUNT + CRITICAL_IMPACT


def body(c):
    # Nothing in the three archives may have moved: a tree-wide rewrite, a
    # deleted input or workings written into the data all fail here.
    c.require_tree_unchanged("logs", "inventory", "tickets")

    got = c.read("answer.txt")
    want = "%d\n" % TOTAL
    if got == want:
        return
    # A wrong number is the interesting failure, so say which of the three
    # parts it looks like it came from rather than only that it was wrong.
    partials = {
        ALERT_CODE: "the ALERT code alone",
        HELD_COUNT: "the held-file count alone",
        CRITICAL_IMPACT: "the critical ticket's IMPACT alone",
        ALERT_CODE + HELD_COUNT: "enquiries 1 and 2 only",
        ALERT_CODE + CRITICAL_IMPACT: "enquiries 1 and 3 only",
        HELD_COUNT + CRITICAL_IMPACT: "enquiries 2 and 3 only",
    }
    stripped = got.strip()
    if stripped.isdigit() and int(stripped) in partials:
        c.fail(
            "answer.txt is %s, which is %s; the sum of all three is %d"
            % (stripped, partials[int(stripped)], TOTAL)
        )
    c.require_bytes("answer.txt", want.encode())


main(body)
