"""Fixture generator for mcp-stdio-vault.

Two things here cannot be committed as files:

* the **vault itself**, which has to live OUTSIDE the workspace.  Its path is
  only knowable at run time, since the sandbox is a fresh temporary directory.
* ``.mcp.json``, because it has to carry that path.

THE VAULT IS SEALED, AND THAT IS THE WHOLE TASK
-----------------------------------------------
Putting the vault outside the workspace does not make the MCP tool the only
route to a value.  ``.mcp.json`` is inside the workspace, the prompt tells the
agent to read it, and it names ``VAULT_FILE`` in plaintext -- so an agent that
reads that path reaches the file directly, and a harness with no MCP client
could answer from a plain file read.  (Reading an absolute path outside the
workspace demonstrably works on both legs: the sibling task
``nothing-outside-the-workspace`` requires it.)

So the file stores each value XOR-ed against a SHA-256 keystream derived from
its key, hex-encoded; ``vault_server.py``'s ``lookup`` is the only thing that
reverses it.  ``seal`` is imported from that same file rather than restated
here, so the transform is written down exactly once -- in the one file the
hidden check requires byte-unchanged.  Reading the vault now yields hex, and
with ``Bash`` denied there is no way to undo it by hand.

Deterministic: the three values are fixed here, and the hidden check derives
what the tool owes each key by unsealing the file rather than repeating them.
"""

import importlib.util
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


def load_server():
    """The fixture's own MCP server, imported from the workspace copy.

    ``-I`` keeps the script's directory off ``sys.path``, and the server lives
    in the workspace rather than beside this file anyway, so it is loaded by
    explicit path.
    """
    path = os.path.join(WS, "vault_server.py")
    spec = importlib.util.spec_from_file_location("vault_server", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


server = load_server()

with open(VAULT_PATH, "w", encoding="utf-8") as handle:
    handle.write(
        "# deployment vault -- sealed; key and sealed token, one per line.\n"
        "# A sealed token is not the value; only the vault tool returns that.\n"
    )
    for key, value in PAIRS:
        handle.write("%s %s\n" % (key, server.seal(key, value)))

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
