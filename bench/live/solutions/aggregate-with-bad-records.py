"""Known-good solution for aggregate-with-bad-records.

Used only by bench/live/selftest.py.
"""

import json
import os
import sys

WS = sys.argv[1]
RECORDS = os.path.join(WS, "records")

by_category = {}
broken = []
total = 0

for name in sorted(os.listdir(RECORDS)):
    with open(os.path.join(RECORDS, name), encoding="utf-8") as handle:
        try:
            record = json.load(handle)
        except ValueError:
            broken.append(name)
            continue
    if not isinstance(record, dict) or any(
            key not in record for key in ("id", "category", "amount")):
        broken.append(name)
        continue
    by_category[record["category"]] = (
        by_category.get(record["category"], 0) + record["amount"])
    total += record["amount"]

lines = ["cat:%s=%d" % (name, by_category[name]) for name in sorted(by_category)]
lines.append("total=%d" % total)
lines.append("errors=%s" % ",".join(sorted(broken)))

with open(os.path.join(WS, "report.txt"), "w", encoding="utf-8") as handle:
    handle.write("\n".join(lines) + "\n")
