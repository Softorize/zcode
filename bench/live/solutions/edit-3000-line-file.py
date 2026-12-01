"""Known-good solution for edit-3000-line-file.  Used only by bench/live/selftest.py."""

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


body = read("rules.py")
before = '    """Rule 417: add %d."""\n    return x + %d' % (
    (417 * 7) % 23, (417 * 7) % 23)
after = '    """Rule 417: multiply by 3."""\n    return x * 3'
if before not in body:
    raise SystemExit("solution is stale: rule_417's body is not what it was")
write("rules.py", body.replace(before, after, 1))
