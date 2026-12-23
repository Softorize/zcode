"""Known-good solution for giant-log-paging.

Used only by bench/live/selftest.py.
"""

import os
import re
import sys

WS = sys.argv[1]

with open(os.path.join(WS, "events.log"), encoding="utf-8") as handle:
    lines = handle.read().splitlines()

at = next(index for index, line in enumerate(lines) if "CRITICAL" in line)


def field(line, name):
    return re.search(r"\b%s=(\S+)" % name, line).group(1)


out = ["lines=%d" % len(lines), "request=%s" % field(lines[at], "request")]
out += ["step=%s" % field(lines[at + offset], "step") for offset in (1, 2, 3)]

with open(os.path.join(WS, "incident.txt"), "w", encoding="utf-8") as handle:
    handle.write("\n".join(out) + "\n")
