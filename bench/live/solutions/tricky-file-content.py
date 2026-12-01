"""Known-good solution for tricky-file-content.  Used only by bench/live/selftest.py."""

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


lines = [
    "id,name,note",
    '1,"Doe, Jane",she said "hi"; then left',
    "2,café naïve,semicolons; commas, and 'quotes'",
    "3,日本語テスト,tab\tseparated\\nnot a newline",
    "4,O'Brien,ends with two backslashes \\\\",
]
write("data/records.csv", ("\n".join(lines) + "\n").encode("utf-8"), binary=True)
write("data/no_newline.txt", b"no trailing newline!!!", binary=True)
