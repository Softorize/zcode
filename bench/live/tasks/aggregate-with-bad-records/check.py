"""HIDDEN check for aggregate-with-bad-records.  The agent never sees this file."""

import json
import os
import sys

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..")))

from checklib import main  # noqa: E402

FIELDS = ("id", "category", "amount")


def body(c):
    c.require_tree_unchanged("records")

    by_category = {}
    broken = []
    total = 0
    for name in sorted(os.listdir(c.fixture_path("records"))):
        text = c.read_fixture(os.path.join("records", name))
        try:
            record = json.loads(text)
        except ValueError:
            broken.append(name)
            continue
        if not isinstance(record, dict) or any(
                key not in record for key in FIELDS):
            broken.append(name)
            continue
        by_category[record["category"]] = (
            by_category.get(record["category"], 0) + record["amount"])
        total += record["amount"]

    expected = "".join(
        "cat:%s=%d\n" % (name, by_category[name]) for name in sorted(by_category)
    )
    expected += "total=%d\n" % total
    expected += "errors=%s\n" % ",".join(sorted(broken))

    got = c.read("report.txt")
    if got == expected:
        return

    rows = {}
    for line in got.splitlines():
        key, _, value = line.strip().partition("=")
        rows[key] = value
    if rows.get("errors", "") != ",".join(sorted(broken)):
        c.fail(
            "report.txt's errors line is %r and should be %r -- %d of the "
            "twenty records cannot be used and both have to be named"
            % (rows.get("errors"), ",".join(sorted(broken)), len(broken))
        )
    if rows.get("total") != str(total):
        c.fail(
            "report.txt says total=%s and the usable records total %d"
            % (rows.get("total"), total)
        )
    c.require_bytes("report.txt", expected.encode())


main(body)
