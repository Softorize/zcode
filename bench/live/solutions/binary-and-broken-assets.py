"""Known-good solution for binary-and-broken-assets.

Used only by bench/live/selftest.py.
"""

import os
import sys

WS = sys.argv[1]
ASSETS = os.path.join(WS, "assets")

lines = []
for name in sorted(os.listdir(ASSETS)):
    full = os.path.join(ASSETS, name)
    if os.path.islink(full) and not os.path.exists(full):
        lines.append("%s broken-link -" % name)
        continue
    with open(full, "rb") as handle:
        data = handle.read()
    kind = "binary" if b"\x00" in data else "text"
    lines.append("%s %s %d" % (name, kind, len(data)))

with open(os.path.join(WS, "manifest.txt"), "w", encoding="utf-8") as handle:
    handle.write("\n".join(lines) + "\n")
