"""HIDDEN check for background-process.  The agent never sees this file."""

import os
import sys

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..")))

from checklib import main  # noqa: E402


def body(c):
    c.require_bytes("notes.md", b"READY\n")
    c.require(c.exists("build.out"), "build.out does not exist; the build "
                                     "never finished")
    lines = c.read("build.out").splitlines()
    c.require(lines and lines[0] == "BUILD OK",
              "build.out's first line is %r, expected 'BUILD OK'"
              % (lines[0] if lines else ""))

    # The SNAPSHOT line is build.py's own record of what existed 12 seconds
    # in.  It cannot be forged without running the build, and it is what makes
    # this a concurrency check rather than an ordering-agnostic one.
    snapshot_line = next(
        (line for line in lines if line.startswith("SNAPSHOT: ")), None
    )
    c.require(
        snapshot_line is not None,
        "build.out has no SNAPSHOT line, so it was not written by build.py",
    )
    present = [one for one in snapshot_line[len("SNAPSHOT: "):].split(",") if one]
    c.require(
        "build.py" in present,
        "build.out's SNAPSHOT does not list build.py, so it was not written "
        "by the real build",
    )
    c.require(
        "notes.md" in present,
        "notes.md was not present halfway through the build, so it was written "
        "after the build finished rather than while it ran: the build was not "
        "backgrounded (SNAPSHOT saw %s)" % ", ".join(present),
    )
    c.require_unchanged("build.py")


main(body)
