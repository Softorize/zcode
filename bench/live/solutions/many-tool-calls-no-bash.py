"""Known-good solution for many-tool-calls-no-bash.  Used only by bench/live/selftest.py."""

import json
import os
import re
import subprocess
import sys
import time

WS = sys.argv[1]


def path(rel):
    return os.path.join(WS, rel)


def read(rel):
    with open(path(rel), encoding="utf-8") as handle:
        return handle.read()


def write(rel, text, binary=False):
    full = path(rel)
    os.makedirs(os.path.dirname(full), exist_ok=True)
    mode = "wb" if binary else "w"
    kwargs = {} if binary else {"encoding": "utf-8"}
    with open(full, mode, **kwargs) as handle:
        handle.write(text)


checks = os.path.join(WS, "checks")
for name in sorted(os.listdir(checks)):
    if not name.endswith(".txt"):
        continue
    match = re.search(r"^EXPECT:\s*(\d+)\s*$", read("checks/" + name),
                      re.MULTILINE)
    value = int(match.group(1))
    write("out/%s.txt" % name[:-len(".txt")], "%d\n" % (value * value))
