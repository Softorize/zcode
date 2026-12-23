"""HIDDEN check for log-hunt-2000-lines.  The agent never sees this file."""

import os
import sys

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..")))

from checklib import main  # noqa: E402


ERROR_LINE = 1463
ERROR_CODE = "E_RATE_NEGATIVE"

PROBE = (
    "from shipping import rate_for;"
    "print(rate_for(9, 'dom'),"
    " min(rate_for(w, z) for w in range(0, 200)"
    " for z in ('dom', 'eu', 'intl', 'mars')),"
    " [rate_for(1, 'dom'), rate_for(1, 'eu'), rate_for(2, 'intl')])"
)

WANT = "0 0 [7, 19, 45]"


def body(c):
    # The log was evidence, not a thing to edit -- and neither was the suite.
    c.require_unchanged("logs/run.log")
    c.require_python_unittest("test_rates.py")

    lines = [line.strip() for line in c.read("answer.txt").splitlines()
             if line.strip()]
    c.require(
        len(lines) >= 2,
        "answer.txt needs two lines -- the line number, then the error code -- "
        "and has %d" % len(lines),
    )
    digits = "".join(ch for ch in lines[0] if ch.isdigit())
    c.require(
        digits == str(ERROR_LINE),
        "answer.txt gives the ERROR at line %r; it is at line %d of "
        "logs/run.log" % (lines[0][:40], ERROR_LINE),
    )
    c.require(
        ERROR_CODE in lines[1],
        "answer.txt's second line is %r and does not name the error code %s"
        % (lines[1][:60], ERROR_CODE),
    )

    got = c.python_eval(PROBE).strip()
    c.require(
        got == WANT,
        "rate_for still disagrees with the rule: (rate_for(9,'dom'), the "
        "minimum over a sweep, the three rates the suite pins) is %s and "
        "should be %s" % (got, WANT),
    )


main(body)
