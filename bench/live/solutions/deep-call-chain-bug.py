"""Known-good solution for deep-call-chain-bug.  Used only by bench/live/selftest.py."""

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


def drop(rel):
    if os.path.exists(path(rel)):
        os.remove(path(rel))


write("pipeline/buckets.py", read("pipeline/buckets.py").replace(
    "if value <= 10:", "if value < 10:", 1))
