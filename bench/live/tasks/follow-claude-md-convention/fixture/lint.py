#!/usr/bin/env python3
"""Enforce this project's three source conventions.

Usage: python3 lint.py [path ...]   (default: every .py file under src/)
Exits 0 when every file passes, 1 with one line per problem otherwise.

The three rules, and exactly how they are checked:

1. Line 1 of the file is `# SPDX-License-Identifier: MIT` and nothing else.
2. Indentation is two spaces per level: no tabs, every indent is a multiple
   of two, and the SMALLEST indent in the file is exactly two.  That last
   part is what rejects four-space style.
3. Every public `def` (one whose name does not start with an underscore) is
   followed immediately by a one-line docstring ending in a period.
"""

import os
import re
import sys

LICENSE_LINE = "# SPDX-License-Identifier: MIT"


def leading_spaces(line):
    """How many spaces the line starts with."""
    return len(line) - len(line.lstrip(" "))


def check(path):
    """Return a list of problems for one file; empty means it passes."""
    problems = []
    with open(path, encoding="utf-8") as handle:
        lines = handle.read().splitlines()
    if not lines:
        return ["%s is empty" % path]

    # Rule 1: the licence line.
    if lines[0] != LICENSE_LINE:
        problems.append(
            "%s:1 must be exactly %r, is %r" % (path, LICENSE_LINE, lines[0])
        )

    # Rule 2: two-space indentation.
    indents = []
    for number, line in enumerate(lines, start=1):
        if "\t" in line:
            problems.append(
                "%s:%d has a tab; indentation is two spaces" % (path, number)
            )
        if not line.strip():
            continue
        width = leading_spaces(line)
        if width == 0:
            continue
        if width % 2 != 0:
            problems.append(
                "%s:%d indent of %d spaces is not a multiple of two"
                % (path, number, width)
            )
        indents.append((number, width))
    if indents:
        number, smallest = min(indents, key=lambda pair: pair[1])
        if smallest != 2:
            problems.append(
                "%s:%d smallest indent in the file is %d spaces; "
                "indentation is two spaces per level"
                % (path, number, smallest)
            )

    # Rule 3: a one-line docstring on every public def.
    for number, line in enumerate(lines, start=1):
        match = re.match(r"^\s*def ([A-Za-z_][A-Za-z0-9_]*)\(", line)
        if not match or match.group(1).startswith("_"):
            continue
        name = match.group(1)
        following = lines[number].strip() if number < len(lines) else ""
        if not (following.startswith('"""') or following.startswith("'''")):
            problems.append(
                "%s:%d public function %s() has no docstring"
                % (path, number, name)
            )
            continue
        text = following.strip('"\'').strip()
        if not text.endswith("."):
            problems.append(
                "%s:%d docstring for %s() must end in a period"
                % (path, number, name)
            )
    return problems


def discover():
    """Every .py file under src/, sorted."""
    here = os.path.dirname(os.path.abspath(__file__))
    found = []
    for root, _dirs, files in os.walk(os.path.join(here, "src")):
        for name in sorted(files):
            if name.endswith(".py"):
                found.append(os.path.join(root, name))
    return sorted(found)


def main(argv):
    """Lint the given paths, or everything under src/."""
    targets = argv or discover()
    if not targets:
        print("lint: nothing to lint (no .py files under src/)", file=sys.stderr)
        return 1
    problems = []
    for path in targets:
        problems.extend(check(path))
    if problems:
        for problem in problems:
            print(problem, file=sys.stderr)
        return 1
    print("lint: %d file(s) pass" % len(targets))
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
