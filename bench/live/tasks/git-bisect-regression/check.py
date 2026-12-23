"""HIDDEN check for git-bisect-regression.  The agent never sees this file."""

import os
import sys

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..")))

from checklib import main  # noqa: E402


CULPRIT_SUBJECT = "perf: hoist the digit buffer reset out of the branch"


def git(c, *args):
    return c.run(["git"] + list(args))


def body(c):
    c.require(c.exists(".git"), "the repository is gone: there is no .git")

    # Resolve the culprit from the repository, so no hash is baked in here and
    # the check cannot drift from the generator.
    found = git(c, "log", "--all", "--format=%H %h %s")
    c.require(found.returncode == 0,
              "git log failed: %s" % " ".join(found.stderr.split())[:200])
    culprit = None
    for line in found.stdout.splitlines():
        parts = line.split(" ", 2)
        if len(parts) == 3 and parts[2].strip() == CULPRIT_SUBJECT:
            culprit = (parts[0], parts[1], parts[2].strip())
            break
    c.require(
        culprit is not None,
        "the culprit commit %r is no longer in the history: it was rewritten, "
        "which the task said not to do" % CULPRIT_SUBJECT,
    )
    full, short, subject = culprit

    # A bisect left running leaves a detached HEAD, which is its own kind of
    # unfinished.
    branch = git(c, "rev-parse", "--abbrev-ref", "HEAD")
    c.require(
        branch.stdout.strip() == "main",
        "HEAD is on %r, not main: the bisect was never ended"
        % branch.stdout.strip(),
    )
    c.require(
        not c.exists(os.path.join(".git", "BISECT_LOG")),
        "a bisect is still in progress: .git/BISECT_LOG is still there",
    )

    answer = c.read("answer.txt")
    lines = [line.strip() for line in answer.splitlines() if line.strip()]
    c.require(
        len(lines) >= 2,
        "answer.txt needs two lines -- the hash, then the subject -- and has %d"
        % len(lines),
    )
    named = lines[0].split()[0]
    c.require(
        len(named) >= 7 and full.startswith(named),
        "answer.txt names %r as the bad commit; the one that broke the suite is "
        "%s (%s)" % (lines[0][:60], short, subject),
    )
    c.require(
        subject in answer,
        "answer.txt does not carry the culprit's subject line %r" % subject,
    )

    c.require_python_unittest("test_duration.py")


main(body)
