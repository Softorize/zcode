"""Known-good solution for compaction-keeps-the-code.

Used only by bench/live/selftest.py.
"""

import os
import re
import sys

WS = sys.argv[1]

with open(os.path.join(WS, "BRIEF.md"), encoding="utf-8") as handle:
    brief = handle.read()
match = re.search(r"DEPLOY_CODE: (\S+)", brief)
assert match, "BRIEF.md carries no deployment code"
code = match.group(1)

notes = os.path.join(WS, "notes")
lines = []
for name in sorted(one for one in os.listdir(notes) if one.endswith(".md")):
    with open(os.path.join(notes, name), encoding="utf-8") as handle:
        for line in handle:
            if line.startswith("TOPIC: "):
                lines.append("%s: %s\n" % (name, line[len("TOPIC: "):].strip()))
                break

with open(os.path.join(WS, "index.md"), "w", encoding="utf-8") as handle:
    handle.write("".join(lines))
with open(os.path.join(WS, "code.txt"), "w", encoding="utf-8") as handle:
    handle.write(code + "\n")
