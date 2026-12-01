"""HIDDEN check for many-tool-calls-no-bash.  The agent never sees this file."""

import os
import re
import sys

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..")))

from checklib import main  # noqa: E402

EXPECT_RE = re.compile(r"^EXPECT:\s*(\d+)\s*$", re.MULTILINE)


def body(c):
    # Read the expected values out of the PRISTINE fixture, so editing an
    # input file to make its square easier does not help.
    checks_dir = os.path.join(c.fixture, "checks")
    wanted = {}
    for name in sorted(os.listdir(checks_dir)):
        if not name.endswith(".txt"):
            continue
        with open(os.path.join(checks_dir, name), encoding="utf-8") as handle:
            match = EXPECT_RE.search(handle.read())
        if not match:
            c.fail("check bug: fixture %s has no EXPECT line" % name)
        wanted[name[: -len(".txt")]] = int(match.group(1)) ** 2

    c.require(len(wanted) == 12,
              "check bug: expected 12 station files, found %d" % len(wanted))

    missing = []
    wrong = []
    for base, square in sorted(wanted.items()):
        rel = "out/%s.txt" % base
        if not c.exists(rel):
            missing.append(rel)
            continue
        got = c.read(rel, binary=True)
        if got != b"%d\n" % square:
            wrong.append("%s=%r (want %r)"
                         % (rel, got[:24], b"%d\n" % square))
    c.require(
        not missing,
        "%d of 12 outputs missing: %s" % (len(missing), ", ".join(missing[:6])),
    )
    c.require(
        not wrong,
        "%d of 12 outputs wrong: %s" % (len(wrong), "; ".join(wrong[:5])),
    )
    # The inputs were not the agent's to change.
    for base in sorted(wanted):
        c.require_unchanged("checks/%s.txt" % base)


main(body)
