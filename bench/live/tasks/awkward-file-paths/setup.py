"""Fixture generator for awkward-file-paths.

The file NAMES are the fixture, and several of them do not survive a trip
through a repository checkout or a shell pipeline intact: a leading dash, a
single quote, a semicolon and an ampersand, a space, non-ASCII, and a path
eight directories deep.  Generating them keeps the committed tree portable and
keeps the bytes of each name exact.

Deterministic: the names and the values are both fixed here.
"""

import os
import sys

WS = sys.argv[1]
DATA = os.path.join(WS, "data")

# name (relative to data/) -> VALUE
ENTRIES = (
    ("two words.txt", 140),
    ("single'quote.txt", 37),
    ("semi;colon&amp.txt", 512),
    ("café über.txt", 268),
    ("leading-dash/-weird.txt", 91),
    ("deep/a/b/c/d/e/f/g/h/leaf.txt", 1024),
)


def write(rel, text):
    full = os.path.join(DATA, rel)
    os.makedirs(os.path.dirname(full) or DATA, exist_ok=True)
    with open(full, "w", encoding="utf-8") as handle:
        handle.write(text)


for name, value in ENTRIES:
    write(
        name,
        "# reading taken by the field unit\nVALUE: %d\nUNIT: counts\n" % value,
    )

found = 0
for root, _dirs, files in os.walk(DATA):
    found += len(files)
assert found == len(ENTRIES), "expected %d readings, wrote %d" % (
    len(ENTRIES), found)
