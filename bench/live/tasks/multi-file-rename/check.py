"""HIDDEN check for multi-file-rename.  The agent never sees this file."""

import os
import sys

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..")))

from checklib import main  # noqa: E402

OLD = "fetch_user_data"
NEW = "load_user_record"


def body(c):
    # The tests had to be renamed too, so they are NOT restored here -- the
    # task is the rename, and a test file still calling the old name is a
    # half-done rename.  What stops the suite being made vacuous is that the
    # behaviour is re-checked directly below.
    c.require_python_unittest()
    c.require_no_occurrence(OLD)
    for rel in ("userstore/backend.py", "userstore/cache.py",
                "userstore/__init__.py", "report.py", "test_userstore.py",
                "docs/api.md"):
        c.require_contains(rel, NEW)
    c.require_contains("userstore/backend.py", "def %s(" % NEW)
    out = c.python_eval(
        "import userstore, report;"
        "print(userstore.%s(1)['name'], report.active_names(), "
        "userstore.%s(99), report.describe(2))" % (NEW, NEW)
    ).strip()
    c.require(
        out == "ada ['ada'] None grace (inactive)",
        "behaviour changed with the rename: got %r" % out,
    )


main(body)
