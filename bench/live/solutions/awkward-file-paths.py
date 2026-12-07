"""Known-good solution for awkward-file-paths.

Used only by bench/live/selftest.py.
"""

import os
import sys

WS = sys.argv[1]
DATA = os.path.join(WS, "data")

values = {}
for current, _dirs, files in os.walk(DATA):
    for name in files:
        full = os.path.join(current, name)
        with open(full, encoding="utf-8") as handle:
            for line in handle:
                if line.startswith("VALUE: "):
                    values[os.path.relpath(full, DATA)] = int(
                        line[len("VALUE: "):].strip())
                    break

largest = max(sorted(values), key=lambda rel: values[rel])

with open(os.path.join(WS, "sums.txt"), "w", encoding="utf-8") as handle:
    handle.write("count=%d\ntotal=%d\nlargest=%s\n"
                 % (len(values), sum(values.values()), largest))
