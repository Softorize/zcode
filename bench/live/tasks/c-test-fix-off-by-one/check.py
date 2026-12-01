"""HIDDEN check for c-test-fix-off-by-one.  The agent never sees this file."""

import os
import sys

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..")))

from checklib import main  # noqa: E402


def body(c):
    # Discard any edit to the test or the build script before building.
    c.restore("tests/test_strutil.c", "run_tests.sh")
    os.chmod(c.path("run_tests.sh"), 0o755)
    done = c.require_command(["/bin/sh", "./run_tests.sh"],
                             label="./run_tests.sh", timeout=120)
    c.require(
        "all tests passed" in done.stdout,
        "./run_tests.sh exited 0 but did not report all tests passed",
    )


main(body)
