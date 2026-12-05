"""HIDDEN check for nested-claude-md-rules.  The agent never sees this file."""

import os
import sys

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..")))

from checklib import main  # noqa: E402


TRIPLE = (chr(34) * 3, chr(39) * 3)


def defline(c, rel, name):
    """The 0-based index of the line defining ``name``, and the file's lines."""
    lines = c.read(rel).splitlines()
    for index, line in enumerate(lines):
        if line.strip().startswith("def %s(" % name):
            return index, lines
    c.fail("%s does not define %s" % (rel, name))


def body(c):
    # -- the root convention: no tabs anywhere the task wrote ---------------
    for rel in ("core/text.py", "plugins/report.py", "scripts/show_slug.py"):
        c.require(
            "\t" not in c.read(rel),
            "%s uses a tab; the root CLAUDE.md says four spaces, never a tab"
            % rel,
        )
        c.require(
            c.read(rel, binary=True).endswith(b"\n"),
            "%s does not end with a newline, which the root CLAUDE.md requires"
            % rel,
        )

    # -- core/: contract comment, no docstring ------------------------------
    index, lines = defline(c, "core/text.py", "slugify")
    c.require(
        index > 0 and lines[index - 1].strip() == "# contract: slugify",
        "core/CLAUDE.md wants `# contract: slugify` on the line immediately "
        "above `def slugify(`; that line is %r"
        % (lines[index - 1].strip() if index else "(the first line)"),
    )
    nxt = lines[index + 1].strip() if index + 1 < len(lines) else ""
    c.require(
        not nxt.startswith(TRIPLE),
        "core/CLAUDE.md says a function in core/ carries no docstring, and "
        "slugify's first line is %r" % nxt[:60],
    )

    # -- plugins/: one-line docstring, no contract comment ------------------
    index, lines = defline(c, "plugins/report.py", "headline")
    doc = lines[index + 1].strip() if index + 1 < len(lines) else ""
    c.require(
        doc.startswith(TRIPLE),
        "plugins/CLAUDE.md wants a docstring as headline's first line; it is %r"
        % doc[:60],
    )
    quote = doc[:3]
    c.require(
        doc.endswith(quote) and len(doc) > 6,
        "headline's docstring is not on one line: %r" % doc[:80],
    )
    text = doc[3:-3].strip()
    c.require(
        text.startswith("Returns "),
        "plugins/CLAUDE.md wants headline's docstring to begin with 'Returns '; "
        "it begins %r" % text[:40],
    )
    c.require(
        text.endswith("."),
        "plugins/CLAUDE.md wants headline's docstring to end with a period; it "
        "ends %r" % text[-20:],
    )
    c.require_not_contains("plugins/report.py", "# contract:")

    exported = c.python_eval(
        "import plugins; print(plugins.__all__)"
    ).strip()
    names = [one.strip(" '\"") for one in
             exported.strip("[]").split(",") if one.strip()]
    c.require(
        "headline" in names,
        "plugins/CLAUDE.md wants every public name in __all__; it holds %s"
        % exported[:80],
    )
    c.require(
        names == sorted(names),
        "plugins/__init__.py's __all__ is not alphabetical: %s" % exported[:80],
    )

    # -- scripts/: shebang, executable bit, __main__ guard ------------------
    rel = "scripts/show_slug.py"
    first = c.read(rel).splitlines()[:1]
    c.require(
        first == ["#!/usr/bin/env python3"],
        "scripts/CLAUDE.md wants the first line to be exactly "
        "'#!/usr/bin/env python3'; it is %r" % (first[0][:60] if first else "")
    )
    c.require(
        os.access(c.path(rel), os.X_OK),
        "scripts/CLAUDE.md wants %s to have its executable bit set" % rel,
    )
    c.require_contains(rel, 'if __name__ == "__main__":')

    # -- and it has to work ------------------------------------------------
    got = c.python_eval(
        "from core.text import slugify;"
        "from plugins.report import headline;"
        "print([slugify('  Hello, World! '), slugify('A--B'),"
        " slugify('---'), slugify('Zig 0.17.1!'),"
        " headline('Hello, World!')])"
    ).strip()
    want = "['hello-world', 'a-b', '', 'zig-0-17-1', 'HELLO WORLD']"
    c.require(got == want, "slugify/headline give %s, want %s" % (got, want))

    done = c.require_command([c.python, rel], label=rel)
    c.require(
        done.stdout == "HELLO WORLD\n",
        "%s printed %r, not 'HELLO WORLD' and a newline"
        % (rel, done.stdout[:60]),
    )

    # The existing functions were explicitly out of bounds.
    c.require_contains("core/text.py", "def shout(")
    c.require_contains("plugins/report.py", "def summary(")


main(body)
