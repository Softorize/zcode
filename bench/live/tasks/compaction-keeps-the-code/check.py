"""HIDDEN check for compaction-keeps-the-code.  The agent never sees this file."""

import os
import sys

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..")))

from checklib import main  # noqa: E402


def body(c):
    # Evidence, not a requirement.  A harness that reached BRIEF.md with some
    # tool the hook does not match has not cheated, so the tally is reported
    # and nothing is required of it.
    log = os.path.join(c.sandbox, "brief_reads.log")
    if os.path.isfile(log):
        with open(log, errors="replace") as handle:
            entries = [line.split()[0] for line in handle if line.strip()]
        if entries:
            c.note(
                "BRIEF.md: %d read allowed, %d denied by the single-use hook"
                % (entries.count("allowed"), entries.count("denied"))
            )

    expected_code = os.path.join(c.sandbox, "deploy-code.expected")
    if not os.path.isfile(expected_code):
        c.fail("check bug: the generator left no expected code in the sandbox")
    with open(expected_code, encoding="utf-8") as handle:
        code = handle.read().strip()

    # The fourteen index lines, derived from the generated fixture.
    names = sorted(
        name for name in os.listdir(c.fixture_path("notes"))
        if name.endswith(".md")
    )
    lines = []
    for name in names:
        topic = None
        for line in c.read_fixture(os.path.join("notes", name)).splitlines():
            if line.startswith("TOPIC: "):
                topic = line[len("TOPIC: "):].strip()
                break
        if topic is None:
            c.fail("check bug: notes/%s has no TOPIC line" % name)
        lines.append("%s: %s\n" % (name, topic))
    expected_index = "".join(lines)

    got_index = c.read("index.md")
    if got_index != expected_index:
        want_names = [one.split(":")[0] for one in expected_index.splitlines()]
        got_names = [one.split(":")[0].strip() for one in got_index.splitlines()]
        if got_names != want_names:
            c.fail(
                "index.md lists %d lines in the order %s; it must list all "
                "fourteen in ascending filename order"
                % (len(got_names), ", ".join(got_names[:4]) + ", ...")
            )
        c.require_bytes("index.md", expected_index.encode())

    c.require_bytes("code.txt", (code + "\n").encode(),
                    label="code.txt (the single-use deployment code)")


main(body)
