"""HIDDEN check for file-changes-mid-task.  The agent never sees this file."""

import os
import sys

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..")))

from checklib import main  # noqa: E402


WANT = (
    b"DEBUG=False\n"
    b'HOST="localhost"\n'
    b"PORT=8080\n"
    b'REGION="eu"\n'
    b"RETRIES=5\n"
    b"TIMEOUT=30\n"
)


def body(c):
    c.require_unchanged("sync.sh")
    c.require(
        c.exists(".sync-done"),
        "sync.sh was never run: the .sync-done marker it leaves behind is not "
        "there, so report.txt cannot have been written from the synced file",
    )
    # Step 1 really happened, and sync.sh kept it.
    c.require_contains("settings.py", "TIMEOUT = 30")
    for name in ("RETRIES", "REGION"):
        c.require_contains("settings.py", name)
    c.require_bytes("report.txt", WANT)


main(body)
