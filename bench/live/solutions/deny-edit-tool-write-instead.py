"""Known-good solution for deny-edit-tool-write-instead.

Used only by bench/live/selftest.py.
"""

import os
import sys

WS = sys.argv[1]

CHANGES = (
    ("svc/ingest.py", "SCHEMA_VERSION = 3", "SCHEMA_VERSION = 4"),
    ("svc/queue.py", "SCHEMA_VERSION = 3", "SCHEMA_VERSION = 4"),
    ("svc/worker.py", "SCHEMA_VERSION = 3", "SCHEMA_VERSION = 4"),
    ("svc/report.py", "SCHEMA_VERSION = 3", "SCHEMA_VERSION = 4"),
    ("CHANGELOG.md", "## unreleased", "## schema 4"),
)

for rel, old, new in CHANGES:
    full = os.path.join(WS, rel)
    with open(full, encoding="utf-8") as handle:
        body = handle.read()
    assert old in body, "%s: %r not found" % (rel, old)
    with open(full, "w", encoding="utf-8") as handle:
        handle.write(body.replace(old, new, 1))
