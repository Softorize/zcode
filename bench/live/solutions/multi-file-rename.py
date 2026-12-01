"""Known-good solution for multi-file-rename.  Used only by bench/live/selftest.py."""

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


for rel in ("userstore/__init__.py", "userstore/backend.py",
            "userstore/cache.py", "report.py", "test_userstore.py",
            "docs/api.md"):
    write(rel, read(rel).replace("fetch_user_data", "load_user_record"))
