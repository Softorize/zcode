"""Fixture generator for log-hunt-2000-lines.

Run by bench/live/runner.py (and by selftest.py, through the same helper)
after the committed fixture is copied and before the agent starts.  It must be
deterministic: it IS the fixture, and one that differed between runs would make
the hidden check non-reproducible.
"""

import os
import sys

WS = sys.argv[1]


def path(rel):
    return os.path.join(WS, rel)


def write(rel, text):
    full = path(rel)
    os.makedirs(os.path.dirname(full) or ".", exist_ok=True)
    with open(full, "w", encoding="utf-8") as handle:
        handle.write(text)


# Two thousand lines of plausible batch output with exactly one ERROR in it.
# Generated rather than committed: a 2,000-line log is noise in a diff, and
# the deterministic seed is what makes the line number a real answer.
TOTAL = 2000
ERROR_LINE = 1463  # 1-based

STAGES = ("fetch", "price", "pack", "label", "manifest", "dispatch")
ERROR_CODE = "E_RATE_NEGATIVE"

lines = []
for index in range(1, TOTAL + 1):
    if index == ERROR_LINE:
        lines.append(
            "2024-04-02T11:%02d:%02dZ ERROR  price    "
            "%s shipping/rates.py rate_for(weight_kg=9, zone='dom') "
            "returned -17; a rate may not be negative"
            % ((index // 60) % 60, index % 60, ERROR_CODE)
        )
        continue
    stage = STAGES[index % len(STAGES)]
    level = "DEBUG" if index % 3 else "INFO "
    lines.append(
        "2024-04-02T11:%02d:%02dZ %s %-8s order=%06d %s"
        % ((index // 60) % 60, index % 60, level, stage,
           100000 + index * 7,
           "ok" if index % 7 else "retried once, then ok")
    )

write("logs/run.log", "\n".join(lines) + "\n")

body = open(path("logs/run.log"), encoding="utf-8").read().splitlines()
if len(body) != TOTAL:
    raise SystemExit("setup: wrote %d log lines, expected %d" % (len(body), TOTAL))
errors = [n for n, line in enumerate(body, 1) if " ERROR " in line]
if errors != [ERROR_LINE]:
    raise SystemExit("setup: ERROR lines at %r, expected exactly [%d]"
                     % (errors, ERROR_LINE))
