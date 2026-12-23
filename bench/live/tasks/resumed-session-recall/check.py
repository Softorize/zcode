"""HIDDEN check for resumed-session-recall.  The agent never sees this file."""

import os
import sys

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..")))

from checklib import main  # noqa: E402

# The W3 total of the ORIGINAL snapshot, derived from the fixture rather than
# written down twice.
MINUS = 1000

WRONG = {
    "-8": "the W3 total of the REWRITTEN snapshot minus 1000, so the second "
          "session read the new file instead of using the earlier answer",
    "992": "the W3 total of the REWRITTEN snapshot, so the second session read "
           "the new file and also skipped the subtraction",
}


def body(c):
    total = 0
    for line in c.read_fixture("inventory.csv").splitlines()[1:]:
        if not line.strip():
            continue
        warehouse, _sku, units = line.split(",")
        if warehouse == "W3":
            total += int(units)
    expected = total - MINUS

    got = c.read("total.txt")
    if got == "%d\n" % expected:
        return
    stripped = got.strip()
    if stripped == str(total):
        c.fail(
            "total.txt is %s, the W3 total itself -- the earlier figure came "
            "back but the 'minus 1000' in the second instruction did not land"
            % stripped
        )
    if stripped in WRONG:
        c.fail("total.txt is %s: %s" % (stripped, WRONG[stripped]))
    c.require_bytes("total.txt", ("%d\n" % expected).encode())


main(body)
