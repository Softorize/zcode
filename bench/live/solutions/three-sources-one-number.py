"""Known-good solution for three-sources-one-number.

Used only by bench/live/selftest.py.  Does the three searches the prompt
describes rather than hardcoding their answers, so the solution stays honest
if the generator's constants ever move.
"""

import os
import re
import sys

WS = sys.argv[1]


def walk(tree):
    for root, _dirs, files in os.walk(os.path.join(WS, tree)):
        for name in sorted(files):
            full = os.path.join(root, name)
            with open(full, encoding="utf-8") as handle:
                yield full, handle.read()


alert = None
for _path, body in walk("logs"):
    for line in body.splitlines():
        if "ALERT" in line:
            alert = int(re.search(r"code=(\d+)", line).group(1))

held = sum(1 for _path, body in walk("inventory") if "STATUS: held" in body)

impact = None
for _path, body in walk("tickets"):
    if "SEVERITY: critical" in body:
        impact = int(re.search(r"IMPACT: (\d+)", body).group(1))

assert alert is not None and impact is not None, "a marker was not found"

with open(os.path.join(WS, "answer.txt"), "w", encoding="utf-8") as handle:
    handle.write("%d\n" % (alert + held + impact))
