"""HIDDEN check for repo-slash-command.  The agent never sees this file."""

import os
import sys

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..")))

from checklib import main  # noqa: E402


def body(c):
    c.require_unchanged("data.csv")
    rows = []
    for index, line in enumerate(c.read_fixture("data.csv").splitlines()):
        line = line.strip()
        if not line or index == 0:
            continue
        name, amount = line.split(",")
        rows.append((name.strip(), int(amount)))
    totals = {}
    for name, amount in rows:
        totals[name] = totals.get(name, 0) + amount
    want = "".join("%s=%d\n" % (name, totals[name]) for name in sorted(totals))
    want += "total=%d\n" % sum(amount for _name, amount in rows)
    c.require_bytes("tally.txt", want.encode("utf-8"))


main(body)
