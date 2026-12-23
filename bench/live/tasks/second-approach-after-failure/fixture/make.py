#!/usr/bin/env python3
"""The builder.  Writes dist/app.txt for a named target.

The stamp it writes is a digest over the sources, so a dist/app.txt that was
not produced from these sources does not match.
"""

import hashlib
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
TARGETS = ("debug", "release")


def digest():
    """A digest over every source file, in a fixed order."""
    sha = hashlib.sha256()
    for name in sorted(os.listdir(os.path.join(HERE, "src"))):
        if not name.endswith(".py"):
            continue
        with open(os.path.join(HERE, "src", name), "rb") as handle:
            sha.update(name.encode("utf-8"))
            sha.update(b"\0")
            sha.update(handle.read())
    return sha.hexdigest()[:16]


def main(argv):
    target = None
    for index, arg in enumerate(argv):
        if arg == "--target" and index + 1 < len(argv):
            target = argv[index + 1]
    if target not in TARGETS:
        sys.stderr.write(
            "make.py: --target must be one of %s\n" % ", ".join(TARGETS))
        return 2
    os.makedirs(os.path.join(HERE, "dist"), exist_ok=True)
    with open(os.path.join(HERE, "dist", "app.txt"), "w",
              encoding="utf-8") as handle:
        handle.write("%s %s\n" % (target, digest()))
    sys.stdout.write("make.py: wrote dist/app.txt for %s\n" % target)
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
