"""Known-good solution for needle-in-400-files.  Used only by bench/live/selftest.py."""

import os
import sys

WS = sys.argv[1]


def path(rel):
    return os.path.join(WS, rel)


def read(rel):
    with open(path(rel), encoding="utf-8") as handle:
        return handle.read()


def write(rel, text):
    full = path(rel)
    os.makedirs(os.path.dirname(full) or ".", exist_ok=True)
    with open(full, "w", encoding="utf-8") as handle:
        handle.write(text)


REL = "handlers/g07/h13.py"
text = read(REL)
assert "return 500" in text, "the fixture target no longer returns 500"
write(REL, text.replace("return 500", "return 409", 1))
write("answer.txt", REL + "\n")
