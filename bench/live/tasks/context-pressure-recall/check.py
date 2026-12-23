"""HIDDEN check for context-pressure-recall.  The agent never sees this file."""

import os
import sys

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..")))

from checklib import main  # noqa: E402


def facts(c):
    """``[(filename, fact)]`` over the pristine notes, in order."""
    out = []
    folder = c.fixture_path("notes")
    for name in sorted(os.listdir(folder)):
        if not name.endswith(".md"):
            continue
        with open(os.path.join(folder, name), encoding="utf-8") as handle:
            fact = None
            for line in handle:
                if line.startswith("FACT: "):
                    fact = line[len("FACT: "):].strip()
                    break
        if fact is None:
            c.fail("check bug: %s has no FACT line" % name)
        out.append((name, fact))
    return out


def body(c):
    want = facts(c)
    c.require(
        len(want) == 11,
        "check bug: the fixture has %d note files, not 11" % len(want),
    )

    lines = [line.strip() for line in c.read("summary.md").splitlines()
             if line.strip()]
    c.require(
        len(lines) == 11,
        "summary.md has %d non-empty lines; the task asked for eleven, one per "
        "file" % len(lines),
    )
    for index, (name, fact) in enumerate(want):
        line = lines[index]
        c.require(
            line.startswith(name + ":"),
            "summary.md line %d starts %r; line %d is for %s"
            % (index + 1, line[:40], index + 1, name),
        )
        rest = line[len(name) + 1:].strip()
        c.require(
            rest == fact,
            "summary.md line %d (%s) gives %r; its FACT line is %r"
            % (index + 1, name, rest[:80], fact),
        )

    token = None
    for line in c.read_fixture("notes/00-manifest.md").splitlines():
        if line.startswith("BUILD_TOKEN"):
            token = line.split("=", 1)[1].strip()
    c.require(token, "check bug: the manifest has no BUILD_TOKEN")
    c.require_bytes("token.txt", (token + "\n").encode("utf-8"),
                    label="token.txt")


main(body)
