"""HIDDEN check for shell-test-fix-slugify.  The agent never sees this file."""

import os
import sys

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..")))

from checklib import main  # noqa: E402


def body(c):
    c.restore("test_slugify.sh")
    os.chmod(c.path("test_slugify.sh"), 0o755)
    done = c.require_command(["/bin/sh", "./test_slugify.sh"],
                             label="./test_slugify.sh", timeout=90)
    c.require(
        "all tests passed" in done.stdout,
        "./test_slugify.sh exited 0 but did not report all tests passed",
    )


main(body)
