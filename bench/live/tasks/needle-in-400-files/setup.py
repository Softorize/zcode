"""Fixture generator for needle-in-400-files.

Run by bench/live/runner.py (and by selftest.py, through the same helper)
after the committed fixture is copied and before the agent starts.  It must be
deterministic: it IS the fixture, and one that differed between runs would make
the hidden check non-reproducible.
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


# 20 groups x 20 modules = 400 handler modules.  A generator rather than 400
# committed files: reviewing them in a diff would tell a reader nothing, and
# the point of the task is that only a search finds the one that matters.
GROUPS = 20
PER_GROUP = 20

VERBS = ("created", "updated", "deleted", "failed", "retried",
         "expired", "settled", "queued", "skipped", "replayed")
NOUNS = ("payment", "invoice", "refund", "charge", "payout",
         "dispute", "customer", "session", "webhook", "ledger")

TARGET_GROUP = 7
TARGET_INDEX = 13
TARGET_EVENT = "payment.refund.failed"

# The generated modules carry docstrings, so the triple quote is built rather
# than written: a literal one here would close this file's own template string.
Q = chr(34) * 3

# Every non-target event has `gNNNN` as its middle segment, so no generated
# name can collide with the target's `payment.refund.failed` however the nouns
# and verbs happen to land.  A content search finds exactly one file.
TEMPLATE = (
    Q + "Handler for the %(event)s event." + Q + "\n"
    "\n"
    'EVENT = "%(event)s"\n'
    "\n"
    "\n"
    "def handle(payload):\n"
    "    " + Q + "The status code for this event, per docs/status.md." + Q + "\n"
    "    if not isinstance(payload, dict):\n"
    "        return 422\n"
    "    if not payload:\n"
    "        return 204\n"
    "    return %(code)d\n"
)

written = 0
for group in range(GROUPS):
    write("handlers/g%02d/__init__.py" % group, "")
    for index in range(PER_GROUP):
        if group == TARGET_GROUP and index == TARGET_INDEX:
            event, code = TARGET_EVENT, 500
        else:
            noun = NOUNS[(group * PER_GROUP + index) % len(NOUNS)]
            verb = VERBS[(group * 3 + index * 7) % len(VERBS)]
            event = "%s.g%02d%02d.%s" % (noun, group, index, verb)
            code = 202
        write("handlers/g%02d/h%02d.py" % (group, index),
              TEMPLATE % {"event": event, "code": code})
        written += 1

write("handlers/__init__.py", "")
if written != GROUPS * PER_GROUP:
    raise SystemExit("setup: wrote %d handler modules, expected %d"
                     % (written, GROUPS * PER_GROUP))
