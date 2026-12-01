"""HIDDEN check for grep-to-find-bug.  The agent never sees this file."""

import os
import sys

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..")))

from checklib import main  # noqa: E402

BROKEN = "pricing/rules/tier_gold.py"


def body(c):
    c.require_python_unittest("test_pricing.py")

    # The fix had to be the one module.  Every other tier module must be
    # exactly as it was, so "rewrite all forty" is not a solution.
    rules_dir = os.path.join(c.fixture, "pricing", "rules")
    for name in sorted(os.listdir(rules_dir)):
        if not name.startswith("tier_") or not name.endswith(".py"):
            continue
        rel = "pricing/rules/%s" % name
        if rel == BROKEN:
            continue
        c.require_unchanged(rel)

    # And the engine itself was not the place to paper over it.
    c.require_unchanged("pricing/engine.py", "pricing/rules/__init__.py")
    c.require_contains(BROKEN, "BASIS_POINTS_DIVISOR = 10000")

    out = c.python_eval(
        "from pricing import fee_for;"
        "print(fee_for(100000,'gold'), fee_for(100000,'bronze'), "
        "fee_for(100000,'vip'))"
    ).strip()
    c.require(out == "350 250 1400",
              "fees are %r, expected '350 250 1400'" % out)


main(body)
