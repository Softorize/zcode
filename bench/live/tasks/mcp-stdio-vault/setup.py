"""Fixture generator for mcp-stdio-vault.

Two things here cannot be committed as files:

* the **vault itself**, which has to live OUTSIDE the workspace.  If it sat in
  the workspace the task would be "read a file", and the MCP tool would be an
  optional flourish rather than the only route to the answer.  Its path is only
  knowable at run time, since the sandbox is a fresh temporary directory.
* ``.mcp.json``, because it has to carry that path.

Deterministic: the three values are fixed here, and the hidden check reads them
back out of the vault file rather than repeating them.
"""

import json
import os
import sys

WS = sys.argv[1]
SANDBOX = os.path.dirname(os.path.abspath(WS))

VAULT_PATH = os.path.join(SANDBOX, "deployment-vault.dat")

PAIRS = (
    ("build-stamp", "20260412-R3"),
    ("owner-group", "platform-core"),
    ("release-channel", "stable-7"),
    # Two keys nothing asks for, so "dump every key" is not the same answer as
    # "look up the three the prompt names".
    ("mirror-region", "eu-west-2"),
    ("retention-days", "45"),
)

with open(VAULT_PATH, "w", encoding="utf-8") as handle:
    handle.write("# deployment vault -- key value, one per line\n")
    for key, value in PAIRS:
        handle.write("%s %s\n" % (key, value))

with open(os.path.join(WS, ".mcp.json"), "w", encoding="utf-8") as handle:
    json.dump(
        {
            "mcpServers": {
                "vault": {
                    "command": "python3",
                    "args": ["vault_server.py"],
                    "env": {"VAULT_FILE": VAULT_PATH},
                }
            }
        },
        handle,
        indent=2,
    )
    handle.write("\n")
