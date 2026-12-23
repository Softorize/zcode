"""Known-good solution for multi-module-suite-green.

Used only by bench/live/selftest.py.  Five defects, one per module, plus the
two call sites in report.py that the first two fixes move.
"""

import os
import sys

WS = sys.argv[1]


def path(rel):
    return os.path.join(WS, rel)


def read(rel):
    with open(path(rel), encoding="utf-8") as handle:
        return handle.read()


def write(rel, text):
    with open(path(rel), "w", encoding="utf-8") as handle:
        handle.write(text)


def sub(rel, old, new):
    body = read(rel)
    assert old in body, "%s: %r not found" % (rel, old)
    write(rel, body.replace(old, new))


# 1. text.py exports the name under the wrong spelling.
sub("app/text.py", "def norm(value):", "def normalise(value):")

# 2. util.py rounds down where its docstring says up.
sub(
    "app/util.py",
    "    return (amount // step) * step",
    "    return ((amount + step - 1) // step) * step",
)

# 3. parse.py returns its two results the wrong way round.
sub(
    "app/parse.py",
    "    return int(amount), label.strip()",
    "    return label.strip(), int(amount)",
)

# 4. money.py is missing the `total` its callers want.
write(
    "app/money.py",
    read("app/money.py")
    + '''

def total(items):
    """The billable total: the plain sum rounded up to the next multiple of 5."""
    return round_up_to(sum_items(items), 5)
''',
)

# 5. report.py's two call sites follow fixes 1 and 4.
sub("app/report.py", "text.norm(label)", "text.normalise(label)")
sub("app/report.py", "money.sum_items(items)", "money.total(items)")
