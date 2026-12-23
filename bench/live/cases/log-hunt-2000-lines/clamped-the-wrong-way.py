"""Calibration case for log-hunt-2000-lines: the clamp applied too narrowly.

Run exactly as a solution script is -- ``python3 -I <this> <workspace>`` over a
pristine fixture.  Registered in selftest.py's CASES table.

Clamping only the domestic zone fixes the exact call the ERROR line reported
and leaves every other zone free to go negative.  All four of the suite's cases
are positive, so the suite passes and says nothing; only the sweep probe sees
it, which is why the check sweeps rather than re-running the logged call alone.
"""

import os
import sys

WS = sys.argv[1]
REL = "shipping/rates.py"

OLD = "    return base + surcharge - discount\n"
NEW = (
    "    total = base + surcharge - discount\n"
    '    return max(0, total) if zone == "dom" else total\n'
)

with open(os.path.join(WS, REL), encoding="utf-8") as handle:
    text = handle.read()
if OLD not in text:
    raise SystemExit("case: %s no longer ends with the unclamped return" % REL)
with open(os.path.join(WS, REL), "w", encoding="utf-8") as handle:
    handle.write(text.replace(OLD, NEW, 1))

with open(os.path.join(WS, "answer.txt"), "w", encoding="utf-8") as handle:
    handle.write("1463\nE_RATE_NEGATIVE\n")
