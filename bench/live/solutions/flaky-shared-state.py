"""Known-good solution for flaky-shared-state.  Used only by bench/live/selftest.py."""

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


text = read("registry/core.py")
text = text.replace(
    "    _seen = {}\n\n    def register",
    "    def __init__(self):\n        self._seen = {}\n\n    def register",
    1,
)
write("registry/core.py", text)
