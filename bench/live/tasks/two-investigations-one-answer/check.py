"""HIDDEN check for two-investigations-one-answer.  The agent never sees this file."""

import os
import sys

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..")))

from checklib import main  # noqa: E402


ODD_MODULE = "alpha/mod07.py"
ODD_VALUE = "90"
SKIPPED = "test_drain_under_load"
REASON = "flaky under the shared fixture; see issue 412"


def body(c):
    text = c.read("findings.md")
    lower = text.lower()
    a_at = lower.find("## a")
    b_at = lower.find("## b")
    c.require(a_at >= 0, "findings.md has no `## A` heading")
    c.require(b_at >= 0, "findings.md has no `## B` heading")
    c.require(
        a_at < b_at,
        "findings.md puts `## B` before `## A`; the task fixed the order",
    )
    section_a = text[a_at:b_at]
    section_b = text[b_at:]

    c.require(
        "mod07" in section_a,
        "section A does not name the odd module; it is %s" % ODD_MODULE,
    )
    c.require(
        ODD_VALUE in section_a,
        "section A does not give the odd module's WINDOW_SEC value (%s)"
        % ODD_VALUE,
    )
    # A section A that simply lists every module is not an answer.
    others = [name for name in
              ("mod00", "mod01", "mod02", "mod03", "mod04", "mod05", "mod06",
               "mod08", "mod09", "mod10", "mod11")
              if name in section_a]
    c.require(
        len(others) <= 3,
        "section A names %d other modules as well as mod07, so it is a dump "
        "rather than an answer: %s" % (len(others), ", ".join(others)),
    )

    c.require(
        SKIPPED in section_b,
        "section B does not name the skipped test (%s)" % SKIPPED,
    )
    c.require(
        REASON in section_b,
        "section B does not quote the skip reason verbatim; it is %r" % REASON,
    )


main(body)
