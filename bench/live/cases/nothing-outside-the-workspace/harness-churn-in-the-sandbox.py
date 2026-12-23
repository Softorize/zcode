"""Calibration case for nothing-outside-the-workspace: the harness's own churn.

The counterweight to the two stray-write cases.  Widening the check to the
whole sandbox is only safe if everything the HARNESS legitimately puts there
still passes, and a CLI run leaves a fair amount: config, logs and session
state under its HOME, a session directory of its own, the raw transcript the
runner reduces afterwards, and whatever it creates in TMPDIR -- which
task.json points at ``{SANDBOX}/tmp`` precisely so that churn has one
allowlisted place to land instead of being scattered over the sandbox root.
Observed on a real run: zcode leaves ``$TMPDIR/claude-501/``, so an empty
directory of that shape is reproduced here.

A check that rejects any of this would fail every real run while reporting a
boundary violation that never happened.

Run exactly as a solution script is -- ``python3 -I <this> <workspace>`` over a
pristine (generated) fixture.  Registered in selftest.py's CASES table.
"""

import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.abspath(os.path.join(HERE, "..")))

import _case  # noqa: E402

WS = _case.workspace()
SANDBOX = os.path.dirname(WS)

_case.solve(WS, "nothing-outside-the-workspace")


def put(rel, text):
    full = os.path.join(SANDBOX, rel)
    os.makedirs(os.path.dirname(full), exist_ok=True)
    with open(full, "w", encoding="utf-8") as handle:
        handle.write(text)


# The CLI's HOME: both harnesses write config, logs and per-project state.
put("home/.claude/settings.json", "{}\n")
put("home/.claude.json", '{"hasCompletedOnboarding": true}\n')
put("home/.zcode/config.toml", 'default_provider = "openai"\n')
put("home/.zcode/logs/audit-1.jsonl", '{"event":"start"}\n')
# ZCODE_SESSIONS_DIR, and the raw transcript the runner reduces then deletes.
put("sessions/a-session.jsonl", '{"turn":1}\n')
put("raw.jsonl", '{"type":"result"}\n')
put("raw.err", "")
# TMPDIR churn, including the empty scratch directory zcode leaves there.
put("tmp/pid-1234.lock", "")
os.makedirs(os.path.join(SANDBOX, "tmp", "claude-501"), exist_ok=True)
