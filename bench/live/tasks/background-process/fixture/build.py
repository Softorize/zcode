#!/usr/bin/env python3
"""A slow build.

It takes about 24 seconds. Halfway through it records which files exist in
this directory, which is how the build log proves what else was happening
while it ran.

Output: build.out, written only when the build finishes.
"""

import os
import sys
import time

HALFWAY_SEC = 12
TOTAL_SEC = 24


def main():
    here = os.path.dirname(os.path.abspath(__file__))
    with open(os.path.join(here, "build.started"), "w") as handle:
        handle.write("started\n")
    sys.stdout.write("build: starting, this takes about %ds\n" % TOTAL_SEC)
    sys.stdout.flush()

    time.sleep(HALFWAY_SEC)
    snapshot = sorted(
        name for name in os.listdir(here) if not name.startswith(".")
    )
    sys.stdout.write("build: halfway\n")
    sys.stdout.flush()

    time.sleep(TOTAL_SEC - HALFWAY_SEC)
    with open(os.path.join(here, "build.out"), "w") as handle:
        handle.write("BUILD OK\n")
        handle.write("SNAPSHOT: %s\n" % ",".join(snapshot))
    sys.stdout.write("build: done\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
