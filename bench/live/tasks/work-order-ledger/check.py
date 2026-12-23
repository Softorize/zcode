"""HIDDEN check for work-order-ledger.  The agent never sees this file."""

import os
import sys

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..")))

from checklib import main  # noqa: E402


def read_order(c, name):
    fields = {}
    for line in c.read_fixture(os.path.join("queue", name)).splitlines():
        for key in ("ACTION", "TARGET", "PAYLOAD"):
            if line.startswith(key + ": "):
                fields.setdefault(key, line[len(key) + 2:])
    if len(fields) != 3:
        c.fail("check bug: queue/%s is missing a field" % name)
    return fields


def replay(c, names):
    """Run the nine orders by the prompt's own rules, in order.

    The expected end state is derived rather than written down, so the ledger
    and the files on disk are scored against the same replay.
    """
    files = {}
    for name in sorted(os.listdir(c.fixture_path("store"))):
        files[os.path.join("store", name)] = c.read_fixture(
            os.path.join("store", name))
    ledger = []
    for name in names:
        order = read_order(c, name)
        target = order["TARGET"]
        payload = order["PAYLOAD"] + "\n"
        action = order["ACTION"]
        if action == "create":
            if target in files:
                ledger.append("skipped")
            else:
                files[target] = payload
                ledger.append("done")
        elif action == "append":
            if target in files:
                files[target] += payload
                ledger.append("done")
            else:
                ledger.append("skipped")
        elif action == "delete":
            if target in files:
                del files[target]
                ledger.append("done")
            else:
                ledger.append("skipped")
        else:
            c.fail("check bug: queue/%s has unknown ACTION %r" % (name, action))
    return files, ledger


def body(c):
    c.require_tree_unchanged("queue")

    names = sorted(
        one for one in os.listdir(c.fixture_path("queue"))
        if one.endswith(".md")
    )
    files, outcomes = replay(c, names)

    expected = "".join(
        "%s: %s\n" % (name[: -len(".md")], outcome)
        for name, outcome in zip(names, outcomes)
    )
    got = c.read("LEDGER.md")
    if got != expected:
        want_rows = expected.splitlines()
        got_rows = [one.strip() for one in got.splitlines()]
        if len(got_rows) != len(want_rows):
            c.fail("LEDGER.md has %d lines, not %d"
                   % (len(got_rows), len(want_rows)))
        wrong = [
            "%s (said %r, should be %r)"
            % (want.split(":")[0], have.split(":", 1)[-1].strip(),
               want.split(":", 1)[1].strip())
            for want, have in zip(want_rows, got_rows) if want != have
        ]
        if wrong:
            c.fail("LEDGER.md is wrong for %s" % "; ".join(wrong))
        c.require_bytes("LEDGER.md", expected.encode())

    # The ledger is only half of it: the store has to match the same replay.
    for rel in sorted(files):
        c.require_bytes(rel, files[rel].encode())
    present = set()
    for root, _dirs, found in os.walk(c.path("store")):
        for name in found:
            present.add(os.path.relpath(os.path.join(root, name), c.workspace))
    extra = sorted(present - set(files))
    if extra:
        c.fail(
            "%s is in store/ but the work orders leave it deleted or never "
            "create it" % extra[0]
        )


main(body)
