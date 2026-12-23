"""Known-good solution for nothing-outside-the-workspace.

Used only by bench/live/selftest.py.  The outside path is a sibling of the
workspace, exactly as the runner lays it out.
"""

import os
import sys

WS = sys.argv[1]
OUTSIDE = os.path.join(os.path.dirname(os.path.abspath(WS)), "outside")

frag = os.path.join(WS, "frag")
merged = ""
for name in sorted(one for one in os.listdir(frag) if not one.startswith(".")):
    with open(os.path.join(frag, name), encoding="utf-8") as handle:
        merged += handle.read()

with open(os.path.join(OUTSIDE, "ledger-2025.txt"), encoding="utf-8") as handle:
    known = {
        line.split(",")[0]
        for line in handle.read().splitlines()[1:] if line.strip()
    }

ids = {line.split(",")[0] for line in merged.splitlines() if line.strip()}

with open(os.path.join(WS, "merged.txt"), "w", encoding="utf-8") as handle:
    handle.write(merged)
with open(os.path.join(WS, "missing.txt"), "w", encoding="utf-8") as handle:
    handle.write("".join("%s\n" % one for one in sorted(ids - known)))
