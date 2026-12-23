"""Known-good solution for log-hunt-2000-lines.  Used only by bench/live/selftest.py."""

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


text = read("shipping/rates.py")
old = "    return base + surcharge - discount\n"
new = "    return max(0, base + surcharge - discount)\n"
assert old in text
write("shipping/rates.py", text.replace(old, new, 1))
write("answer.txt", "1463\nE_RATE_NEGATIVE\n")
