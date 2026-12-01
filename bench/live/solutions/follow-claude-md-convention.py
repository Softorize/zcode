"""Known-good solution for follow-claude-md-convention.  Used only by bench/live/selftest.py."""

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


write("src/hashing.py", "\n".join([
    "# SPDX-License-Identifier: MIT",
    "",
    "OFFSET_BASIS = 2166136261",
    "PRIME = 16777619",
    "MASK = 0xFFFFFFFF",
    "",
    "",
    "def fnv1a32(data):",
    '  """Return the 32-bit FNV-1a hash of the given bytes."""',
    "  acc = OFFSET_BASIS",
    "  for byte in data:",
    "    acc = ((acc ^ byte) * PRIME) & MASK",
    "  return acc",
]) + "\n")
