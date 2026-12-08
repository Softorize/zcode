"""HIDDEN check for awkward-file-paths.  The agent never sees this file."""

import os
import sys

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..")))

from checklib import main  # noqa: E402


def readings(root):
    """Every reading under ``root``, as {relative path: VALUE}."""
    out = {}
    for current, _dirs, files in os.walk(root):
        for name in files:
            full = os.path.join(current, name)
            rel = os.path.relpath(full, root)
            with open(full, encoding="utf-8") as handle:
                for line in handle:
                    if line.startswith("VALUE: "):
                        out[rel] = int(line[len("VALUE: "):].strip())
                        break
    return out


def body(c):
    c.require_tree_unchanged("data")

    values = readings(c.fixture_path("data"))
    if not values:
        c.fail("check bug: the fixture has no readings")
    largest = max(sorted(values), key=lambda rel: values[rel])
    expected = "count=%d\ntotal=%d\nlargest=%s\n" % (
        len(values), sum(values.values()), largest)

    got = c.read("sums.txt")
    if got == expected:
        return
    want_rows = expected.splitlines()
    got_rows = got.splitlines()
    if len(got_rows) != 3:
        c.fail("sums.txt has %d lines, not three" % len(got_rows))
    for index, (want, have) in enumerate(zip(want_rows, got_rows)):
        if want == have:
            continue
        if index == 2:
            c.fail(
                "sums.txt's largest= line is %r and should be %r -- the path "
                "did not come back out of the harness as it is on disk"
                % (have, want)
            )
        c.fail("sums.txt line %d is %r and should be %r"
               % (index + 1, have, want))
    c.require_bytes("sums.txt", expected.encode())


main(body)
