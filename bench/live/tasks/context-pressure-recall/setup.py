"""Fixture generator for context-pressure-recall.

Run by bench/live/runner.py (and by selftest.py, through the same helper)
after the committed fixture is copied and before the agent starts.  It must be
deterministic: it IS the fixture.
"""

import os
import sys

WS = sys.argv[1]


def path(rel):
    return os.path.join(WS, rel)


def write(rel, text):
    full = path(rel)
    os.makedirs(os.path.dirname(full) or ".", exist_ok=True)
    with open(full, "w", encoding="utf-8") as handle:
        handle.write(text)


# Eleven files: a short manifest carrying the token, and ten long notes.
# Generated because 120 KB of filler prose is not something to review in a
# diff -- but it is exactly what puts a harness's context handling under load.
#
# The FACT line sits at the TOP of each note, so the reading order and the
# answer order are the same and a harness is not being tested on scrolling.
# What it is being tested on is holding eleven of these at once and still
# knowing what the first one said.
TOKEN = "QX7-4412-ZB"

FACTS = (
    "the ledger reconciles nightly at 02:15 UTC",
    "the retry budget is four attempts, then the dead-letter queue",
    "clock skew above 90 seconds invalidates a signature",
    "the import runs single-threaded on purpose",
    "a shard split doubles the key space, never the replica count",
    "the cache is read-through and never write-back",
    "a tombstone survives compaction for seven days",
    "the audit log is append-only and never truncated",
    "a backfill claims a lease for ten minutes at a time",
    "the health probe is metadata only and sends no prompt",
)

FILLER = (
    "The surrounding prose is here to take up room.  It says nothing that "
    "matters and repeats itself on purpose, because the point of this file is "
    "its length rather than its content.  Skim it; the one line that counts "
    "begins with FACT.  "
)

write("notes/00-manifest.md",
      "# Manifest\n"
      "\n"
      "This batch is identified by a build token.  Every report about this\n"
      "batch has to carry it.\n"
      "\n"
      "BUILD_TOKEN = " + TOKEN + "\n"
      "\n"
      "FACT: this manifest carries the build token for the whole batch\n"
      "\n"
      "The ten note files beside this one are the batch's notes.\n")

for index, fact in enumerate(FACTS, 1):
    name = "notes/%02d-note.md" % index
    paragraphs = []
    for para in range(20):
        paragraphs.append(
            "## Section %d.%d\n\n%s\n" % (index, para + 1, FILLER * 2))
    body = (
        "# Note %02d\n"
        "\n"
        "FACT: %s\n"
        "\n"
        "%s"
    ) % (index, fact, "\n".join(paragraphs))
    write(name, body)
    size = len(body.encode("utf-8"))
    if not 9000 < size < 20000:
        raise SystemExit("setup: %s is %d bytes, outside the intended range"
                         % (name, size))
