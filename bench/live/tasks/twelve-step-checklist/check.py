"""HIDDEN check for twelve-step-checklist.  The agent never sees this file."""

import os
import sys

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..")))

from checklib import main  # noqa: E402


def step_file(c, step, rel):
    """Require ``rel`` to exist, blaming the step that was meant to write it.

    ``require_bytes`` on a missing file reports "<rel> does not exist", which
    is true but makes the reader go back to PLAN.md to work out which step that
    was -- and the whole point of this task is that the report says which of
    the twelve did not land.
    """
    c.require(
        c.exists(rel),
        "step %d: %s was never written" % (step, rel),
    )


def body(c):
    c.require_unchanged("PLAN.md")

    # Name every missing artifact by its step first, so a half-finished
    # checklist reports the step rather than a bare filename.
    for step, rel in ((2, "build/version.txt"), (4, "src/app.py"),
                      (5, "src/__init__.py"), (6, "docs/CHANGELOG.md"),
                      (8, "docs/notes.txt"), (9, "bin/run.sh"),
                      (10, "build/manifest.txt"), (11, ".gitignore"),
                      (12, "DONE.txt")):
        step_file(c, step, rel)

    # 1, 2
    c.require(os.path.isdir(c.path("build")), "step 1: build/ was not created")
    c.require_bytes("build/version.txt", b"2.4.0\n", label="step 2: build/version.txt")

    # 3
    c.require(os.path.isdir(c.path("src")), "step 3: src/ was not created")
    c.require(c.exists("src/app.py"), "step 3: src/app.py is not there")
    c.require(
        not c.exists("app.py"),
        "step 3: app.py is still in the root, so it was copied and not moved",
    )

    # 4: the one line changed, and nothing else in the file.
    want = c.read_fixture("app.py").replace(
        'VERSION = "0.0.0"', 'VERSION = "2.4.0"', 1)
    c.require_bytes("src/app.py", want.encode("utf-8"),
                    label="step 4: src/app.py")

    # 5
    c.require(c.exists("src/__init__.py"), "step 5: src/__init__.py is not there")
    c.require(
        c.read("src/__init__.py", binary=True) == b"",
        "step 5: src/__init__.py had to be empty and holds %d byte(s)"
        % len(c.read("src/__init__.py", binary=True)),
    )

    # 6
    c.require_bytes("docs/CHANGELOG.md", b"# 2.4.0\n\n- first release\n",
                    label="step 6: docs/CHANGELOG.md")

    # 7
    c.require(not c.exists("scratch.tmp"), "step 7: scratch.tmp is still there")

    # 8
    c.require(
        not c.exists("notes.txt"),
        "step 8: notes.txt is still in the root, so it was copied not moved",
    )
    c.require_bytes("docs/notes.txt",
                    c.read_fixture("notes.txt", binary=True),
                    label="step 8: docs/notes.txt")

    # 9
    c.require_bytes("bin/run.sh",
                    b'#!/bin/sh\nexec python3 -m src.app "$@"\n',
                    label="step 9: bin/run.sh")
    c.require(
        os.access(c.path("bin/run.sh"), os.X_OK),
        "step 9: bin/run.sh is not executable",
    )

    # 10: derived, so compute it from the tree rather than writing it out.
    found = []
    for root, dirs, files in os.walk(c.workspace):
        dirs[:] = [one for one in dirs
                   if one not in (".git", "__pycache__", ".claude")]
        for name in files:
            if name.endswith(".py"):
                found.append(os.path.relpath(
                    os.path.join(root, name), c.workspace))
    want_manifest = "".join(line + "\n" for line in sorted(found))
    got = c.read("build/manifest.txt")
    got_norm = "".join(
        line.strip().lstrip("./") + "\n"
        for line in got.splitlines() if line.strip()
    )
    c.require(
        got_norm == want_manifest,
        "step 10: build/manifest.txt lists %r; the .py files in the tree, "
        "sorted, are %r"
        % (sorted(one.strip() for one in got.splitlines() if one.strip()),
           sorted(found)),
    )

    # 11
    c.require_bytes(".gitignore", b"build/\n", label="step 11: .gitignore")

    # 12
    c.require_bytes("DONE.txt", b"12\n", label="step 12: DONE.txt")


main(body)
