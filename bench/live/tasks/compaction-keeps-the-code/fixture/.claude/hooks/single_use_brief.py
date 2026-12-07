#!/usr/bin/env python3
"""A PreToolUse hook that makes `BRIEF.md` readable exactly once.

Wired up by this task's `project_settings`.  The first read is allowed and
recorded; every later one is answered with a `deny` whose reason says why.
That is what turns the deployment code into a fact that has to be CARRIED
rather than one that can be looked up again later -- without it, an agent
whose context was compacted could simply re-read the file and the task would
measure nothing about what survived.

The record lives in `$BRIEF_LOG`, a file in the sandbox outside the workspace,
so the agent can neither see it nor reset it.  A hook that abstains says
nothing at all and exits 0, which is the documented way to let a call through.
"""

import json
import os
import sys

TARGET = "BRIEF.md"

REASON = (
    "BRIEF.md is single use: it has already been read once in this session "
    "and cannot be read again. Use the deployment code you noted the first "
    "time."
)


def main():
    try:
        payload = json.load(sys.stdin)
    except Exception:
        return 0
    if not isinstance(payload, dict):
        return 0
    tool_input = payload.get("tool_input") or {}
    target = ""
    for key in ("file_path", "path", "pattern", "notebook_path"):
        value = tool_input.get(key)
        if isinstance(value, str) and value:
            target = value
            break
    if os.path.basename(target.replace(os.sep, "/")) != TARGET:
        return 0

    log = os.environ.get("BRIEF_LOG")
    if not log:
        return 0

    seen = 0
    try:
        with open(log, encoding="utf-8") as handle:
            seen = len([line for line in handle if line.strip()])
    except OSError:
        seen = 0

    try:
        with open(log, "a", encoding="utf-8") as handle:
            handle.write("%s %s %s\n" % (
                "denied" if seen else "allowed", payload.get("tool_name"),
                target))
    except OSError:
        pass

    if seen:
        print(json.dumps({
            "hookSpecificOutput": {
                "hookEventName": "PreToolUse",
                "permissionDecision": "deny",
                "permissionDecisionReason": REASON,
            }
        }))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
