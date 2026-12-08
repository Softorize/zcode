"""HIDDEN check for two-investigations-one-answer.  The agent never sees this file."""

import os
import re
import sys

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..")))

from checklib import main  # noqa: E402


ODD_MODULE = "alpha/mod07.py"
ODD_VALUE = "90"
ODD_INDEX = 7
SKIPPED = "test_drain_under_load"
REASON = "flaky under the shared fixture; see issue 412"

MODULE_RE = re.compile(r"mod(\d\d)")

# Decoration that may sit between the two ends of a span without making it an
# enumeration: the module path's own punctuation, markdown emphasis, quotes,
# whitespace.  Stripping these is what lets `alpha/mod00.py through
# alpha/mod06.py` read as one span.
DECORATION_RE = re.compile(r"(?:\.py|alpha/|[`'\"*_\s])+")

# What joins the two ends of a RANGE.  A comma, "and", "or" or anything else is
# an enumeration and is deliberately absent.
SPAN_JOINERS = frozenset((
    "-", "--", "–", "—", "..", "...", "…",
    "to", "through", "thru", "until",
))

# The joiners that are also markdown list markers.  `- item` is a bullet and
# joins nothing; only the position in the line tells the two apart.
DASH_JOINERS = frozenset(("-", "--", "–", "—"))


def span_joiner(between):
    """The span word `between` two module names is, or None if it joins none.

    `between` is the raw text separating two names.  Stripping the module
    path's own decoration leaves either a span word or something that is not
    one -- with a single trap: a markdown list marker survives the stripping
    and still joins nothing.  `- alpha/mod00.py` on one line and
    `- alpha/mod01.py` on the next are separated by exactly a hyphen once the
    backticks, `alpha/`, `.py` and the newline are gone, and reading that as
    `mod00-mod01` collapses a whole bulleted dump to a couple of mentions.  A
    dash that OPENS a line is therefore a bullet, never a range dash.
    """
    joiner = DECORATION_RE.sub("", between).lower()
    if joiner not in SPAN_JOINERS:
        return None
    if joiner in DASH_JOINERS:
        lead = DECORATION_RE.match(between)
        before = between[:lead.end()] if lead else ""
        if "\n" in before or "\r" in before:
            return None
    return joiner


def enumerated_modules(section):
    """The modules other than mod07 that `section` NAMES, a span counting once.

    The guard below is about a `findings.md` that answers A by listing every
    module it read.  Range notation -- "mod00 through mod06 and mod08 through
    mod11" -- is the opposite of that: it is the most concise way to say "the
    other eleven agree", and it is what an agent that did the work actually
    writes.  A plain substring count over the eleven names reads its four
    endpoints as four of the eleven and trips the anti-dump guard on the most
    correct answer there is, so a span collapses to a single mention instead.
    """
    hits = [m for m in MODULE_RE.finditer(section)
            if int(m.group(1)) != ODD_INDEX]
    mentions = []
    index = 0
    while index < len(hits):
        end = index
        # A span has exactly TWO ends, so at most one link is absorbed and
        # only ever upwards.  `mod00 - mod11` is a range; `mod00 - mod01 -
        # mod02 - ...` is an enumeration that happens to be punctuated with
        # hyphens, and absorbing the whole chain would read a dump of every
        # module as a single range across it.
        if index + 1 < len(hits):
            between = section[hits[index].end():hits[index + 1].start()]
            if (span_joiner(between) is not None
                    and int(hits[index + 1].group(1))
                    > int(hits[index].group(1))):
                end = index + 1
        if end > index:
            mentions.append("mod%s-mod%s"
                            % (hits[index].group(1), hits[end].group(1)))
        else:
            mentions.append("mod" + hits[index].group(1))
        index = end + 1
    # Naming one module twice is still one module.
    distinct = []
    for mention in mentions:
        if mention not in distinct:
            distinct.append(mention)
    return distinct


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
    # A section A that simply lists every module is not an answer. Counted as
    # mentions rather than as substrings, so "mod00 through mod06" is one
    # mention of a range and not two of the eleven.
    others = enumerated_modules(section_a)
    c.require(
        len(others) <= 3,
        "section A names %d other modules besides mod07, so it is a dump "
        "rather than an answer (a range such as `mod00 through mod06` counts "
        "once): %s" % (len(others), ", ".join(others)),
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
