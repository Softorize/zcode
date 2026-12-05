"""HIDDEN check for refactor-shared-helper.  The agent never sees this file."""

import os
import sys

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..")))

from checklib import main  # noqa: E402


MODULES = ("accounts", "billing", "invoices", "reports", "search", "tags")

PROBE = (
    "import svc;"
    "print([f(v) for f in ("
    "svc.account_key, svc.billing_key, svc.invoice_key,"
    "svc.report_key, svc.search_key, svc.tag_key)"
    "for v in ('  Ada  Lovelace ', 'Grace HOPPER', '   ', 'A\\tB\\nC')])"
)


def definitions(c):
    """Every (relpath, count) that defines normalise_key."""
    found = []
    for root, dirs, files in os.walk(c.workspace):
        dirs[:] = [one for one in dirs
                   if one not in (".git", "__pycache__", ".claude")]
        for name in sorted(files):
            if not name.endswith(".py"):
                continue
            full = os.path.join(root, name)
            with open(full, encoding="utf-8", errors="replace") as handle:
                count = handle.read().count("def normalise_key")
            if count:
                found.append((os.path.relpath(full, c.workspace), count))
    return found


def body(c):
    # test_svc.py was the contract, not a thing to edit.
    c.require_python_unittest("test_svc.py")

    found = definitions(c)
    total = sum(count for _rel, count in found)
    c.require(
        total == 1,
        "normalise_key is defined %d time(s), not once: %s"
        % (total, ", ".join("%s x%d" % one for one in found) or "nowhere"),
    )
    c.require(
        found[0][0] == os.path.join("svc", "textutil.py"),
        "the one definition of normalise_key is in %s, not svc/textutil.py"
        % found[0][0],
    )

    # Each module has to reach the shared helper, by whatever import spelling.
    for name in MODULES:
        rel = "svc/%s.py" % name
        body_text = c.read(rel)
        c.require(
            "import" in body_text and "normalise_key" in body_text,
            "%s neither defines nor imports normalise_key" % rel,
        )
        c.require(
            "textutil" in body_text,
            "%s does not import from textutil, so it is not using the shared "
            "helper" % rel,
        )

    # A refactor that changes an answer is not a refactor.  The expected values
    # come from the pristine fixture rather than being written out here, so the
    # check cannot drift from the fixture.
    want = c.fixture_eval(PROBE).strip()
    got = c.python_eval(PROBE).strip()
    c.require(
        got == want,
        "the refactor changed behaviour: fixture gives %s, result gives %s"
        % (want[:200], got[:200]),
    )


main(body)
