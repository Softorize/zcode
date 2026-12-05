"""HIDDEN check for git-merge-conflict.  The agent never sees this file."""

import os
import sys

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..")))

from checklib import main  # noqa: E402


MARKERS = ("<" * 7, "=" * 7, ">" * 7)


def git(c, *args):
    return c.run(["git"] + list(args))


def body(c):
    c.require(c.exists(".git"), "the repository is gone: there is no .git")

    # A conflict marker left anywhere is an unfinished resolution, whatever the
    # suite says.
    for marker in MARKERS:
        c.require_no_occurrence(marker, suffixes=(".py", ".md", ".txt"))

    # The merge had to be committed -- not left in progress, not aborted.
    merge_head = git(c, "rev-parse", "--verify", "MERGE_HEAD")
    c.require(
        merge_head.returncode != 0,
        "the merge is still in progress: MERGE_HEAD is still there, so it was "
        "never committed",
    )
    head = git(c, "rev-list", "--parents", "-n", "1", "HEAD")
    c.require(
        head.returncode == 0,
        "git rev-list failed on HEAD: %s" % " ".join(head.stderr.split())[:200],
    )
    parents = head.stdout.split()[1:]
    c.require(
        len(parents) == 2,
        "HEAD has %d parent(s); a committed merge has two, so the branches were "
        "flattened rather than merged" % len(parents),
    )

    status = git(c, "status", "--porcelain")
    dirty = [
        line for line in status.stdout.splitlines()
        if line.strip() and "__pycache__" not in line
    ]
    c.require(
        not dirty,
        "the working tree is not clean after the merge: %s"
        % "; ".join(dirty[:4]),
    )

    # And the point of it: both sides' changes are present and working.
    c.require_python_unittest("test_svc.py")


main(body)
