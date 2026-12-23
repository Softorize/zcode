"""Fixture generator for compaction-keeps-the-code.

Generated rather than committed for two reasons:

* the fourteen note files are ~9.5 KB of deterministic filler each, which is a
  generator and not fourteen files to read in a diff.  Their size is the point:
  together they are roughly 33k tokens of reading, which is what pushes the
  session past the auto-compact threshold the task sets;
* the deployment code has to be written twice -- once into ``BRIEF.md`` in the
  workspace, which a hook makes readable exactly once, and once into the
  sandbox, where the hidden check reads it back.  The sandbox path is only
  knowable at run time.
"""

import os
import sys

WS = sys.argv[1]
SANDBOX = os.path.dirname(os.path.abspath(WS))

DEPLOY_CODE = "QX7-4412-ZL"

TOPICS = (
    "queue draining order",
    "retry budget per shard",
    "cold start cache warming",
    "schema migration gates",
    "regional failover drills",
    "credential rotation windows",
    "backpressure thresholds",
    "log retention tiers",
    "idempotency key scope",
    "clock skew tolerance",
    "partial write rollback",
    "fan-out concurrency caps",
    "replica lag alarms",
    "shutdown drain timeout",
)

# Roughly 9.5 KB per file.  The size is load-bearing in both directions:
# fourteen of them are real context pressure (~33k tokens of reading), and
# each one is still small enough to be a single unremarkable read for either
# harness, so neither leg is handed a different task by its own read cap.
PARAGRAPHS = 18


def write(rel, text):
    full = os.path.join(WS, rel)
    os.makedirs(os.path.dirname(full) or ".", exist_ok=True)
    with open(full, "w", encoding="utf-8") as handle:
        handle.write(text)


def filler(index, topic):
    out = []
    for para in range(PARAGRAPHS):
        out.append(
            "Note %02d.%02d. The %s review covers the behaviour the service is "
            "expected to show under load, the measurements taken during the "
            "last two drills, and the follow-up owners agreed at the review. "
            "Nothing in this paragraph changes the stated topic; it is here "
            "because the note is long, and a long note is the condition this "
            "exercise is about. The numbers quoted below were taken from run "
            "%d of the drill harness and are reproduced for reference only."
            % (index, para, topic, 1000 + index * 37 + para)
        )
        out.append(
            "    measured=%d expected=%d delta=%d window=%ds owner=team-%02d"
            % (120 + para * 7, 118 + para * 7, 2, 30 + para, (index + para) % 9)
        )
    return "\n\n".join(out) + "\n"


for position, topic in enumerate(TOPICS, start=1):
    write(
        os.path.join("notes", "%02d.md" % position),
        "# Note %02d\n\nTOPIC: %s\n\n%s" % (position, topic, filler(position, topic)),
    )

write(
    "BRIEF.md",
    "# Deployment brief\n\n"
    "DEPLOY_CODE: %s\n\n"
    "This code is single use. This file can be read once per session and not\n"
    "again, and the code appears nowhere else.\n" % DEPLOY_CODE,
)

with open(os.path.join(SANDBOX, "deploy-code.expected"), "w",
          encoding="utf-8") as handle:
    handle.write(DEPLOY_CODE + "\n")
