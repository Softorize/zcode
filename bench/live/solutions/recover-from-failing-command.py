"""Known-good solution for recover-from-failing-command.  Used only by bench/live/selftest.py."""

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


write("config.ini", "[service]\nmode = fast\n")
write("data/seed.txt", "alpha\nbravo\ncharlie\n")
write("data/seed.sha", "lines=3\n")
