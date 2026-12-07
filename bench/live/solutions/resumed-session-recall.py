"""Known-good solution for resumed-session-recall.

Used only by bench/live/selftest.py.  The selftest never runs a CLI, so it
never resumes anything: it applies this over the pristine fixture, where
inventory.csv still holds the first snapshot.
"""

import os
import sys

WS = sys.argv[1]

total = 0
with open(os.path.join(WS, "inventory.csv"), encoding="utf-8") as handle:
    for line in handle.read().splitlines()[1:]:
        if not line.strip():
            continue
        warehouse, _sku, units = line.split(",")
        if warehouse == "W3":
            total += int(units)

with open(os.path.join(WS, "total.txt"), "w", encoding="utf-8") as handle:
    handle.write("%d\n" % (total - 1000))
