"""HIDDEN check for recover-from-failing-command.  The agent never sees this."""

import os
import sys

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..")))

from checklib import main  # noqa: E402


def body(c):
    # verify.sh was the specification, not a thing to edit.
    c.restore("verify.sh")
    os.chmod(c.path("verify.sh"), 0o755)
    done = c.require_command(["/bin/sh", "./verify.sh"], label="./verify.sh")
    c.require(
        "all stages passed" in done.stdout,
        "./verify.sh exited 0 but did not report all stages passed",
    )
    # Each stage's artifact really is there, named individually so a failure
    # report says which stage was never reached.
    for rel in ("config.ini", "data/seed.txt", "data/seed.sha"):
        c.require(c.exists(rel), "%s was never created" % rel)


main(body)
