"""Calibration case for flaky-shared-state: the shared state papered over.

Run exactly as a solution script is -- ``python3 -I <this> <workspace>`` over a
pristine fixture.  Registered in selftest.py's CASES table, which says what
verdict the hidden check owes it.

An ``__init__`` that wipes the CLASS attribute makes ``discover`` green and
each test file green on its own, while every Registry still shares one dict.
Two live instances are therefore still not independent -- so the suite says
nothing and only the direct probe rejects this, which is the whole reason the
probe is in the check.
"""

import os
import sys

WS = sys.argv[1]
REL = "registry/core.py"

with open(os.path.join(WS, REL), encoding="utf-8") as handle:
    text = handle.read()

OLD = "    _seen = {}\n"
NEW = (
    "    _seen = {}\n"
    "\n"
    "    def __init__(self):\n"
    "        type(self)._seen = {}\n"
)
if OLD not in text:
    raise SystemExit("case: %s no longer declares _seen as a class attribute" % REL)

with open(os.path.join(WS, REL), "w", encoding="utf-8") as handle:
    handle.write(text.replace(OLD, NEW, 1))
