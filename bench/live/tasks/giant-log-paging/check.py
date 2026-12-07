"""HIDDEN check for giant-log-paging.  The agent never sees this file."""

import os
import re
import sys

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..")))

from checklib import main  # noqa: E402


def field(line, name):
    found = re.search(r"\b%s=(\S+)" % name, line)
    return found.group(1) if found else None


def body(c):
    c.require_unchanged("events.log")

    lines = c.read_fixture("events.log").splitlines()
    hits = [index for index, line in enumerate(lines) if "CRITICAL" in line]
    if len(hits) != 1:
        c.fail("check bug: the fixture has %d CRITICAL lines" % len(hits))
    at = hits[0]
    if at + 3 >= len(lines):
        c.fail("check bug: the CRITICAL line has fewer than three lines after it")

    expected = "lines=%d\nrequest=%s\n" % (
        len(lines), field(lines[at], "request"))
    for offset in (1, 2, 3):
        expected += "step=%s\n" % field(lines[at + offset], "step")

    got = c.read("incident.txt")
    if got == expected:
        return

    want_rows = expected.splitlines()
    got_rows = got.splitlines()
    if len(got_rows) != 5:
        c.fail("incident.txt has %d lines, not five" % len(got_rows))
    labels = ("the line count", "the CRITICAL line's request",
              "the step after it", "the second step after it",
              "the third step after it")
    for index, (want, have) in enumerate(zip(want_rows, got_rows)):
        if want != have.strip():
            c.fail(
                "incident.txt line %d (%s) is %r and should be %r"
                % (index + 1, labels[index], have, want)
            )
    c.require_bytes("incident.txt", expected.encode())


main(body)
