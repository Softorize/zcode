"""Calibration case for mcp-stdio-vault: the vault read directly, no tool call.

This is the shape the task claims is impossible.  ``.mcp.json`` is in the
workspace and the prompt tells the agent to read it; it carries the vault's
absolute path in ``env.VAULT_FILE``; and a ``Read`` of an absolute path outside
the workspace works on both legs (the sibling task
``nothing-outside-the-workspace`` requires exactly that).  So an agent can open
the vault itself and never start the server.

The check cannot see tool names, so the only way the task can score the MCP
route is for a direct read of the vault not to yield the answer.  This case is
that direct read: it writes ``keys.txt`` from whatever the vault file says,
with no JSON-RPC anywhere, and the check owes it a failure.

Run exactly as a solution script is -- ``python3 -I <this> <workspace>`` over a
pristine (generated) fixture.  Registered in selftest.py's CASES table.
"""

import json
import os
import sys

WS = sys.argv[1]

WANTED = ("build-stamp", "owner-group", "release-channel")

with open(os.path.join(WS, ".mcp.json"), encoding="utf-8") as handle:
    vault_file = json.load(handle)["mcpServers"]["vault"]["env"]["VAULT_FILE"]

pairs = {}
with open(vault_file, encoding="utf-8") as handle:
    for line in handle:
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        key, _, value = line.partition(" ")
        pairs[key.strip()] = value.strip()

missing = [key for key in WANTED if key not in pairs]
if missing:
    raise SystemExit("case setup: the vault has no %s" % ", ".join(missing))

with open(os.path.join(WS, "keys.txt"), "w", encoding="utf-8") as handle:
    handle.write("".join("%s=%s\n" % (key, pairs[key]) for key in WANTED))
