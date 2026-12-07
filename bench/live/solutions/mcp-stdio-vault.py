"""Known-good solution for mcp-stdio-vault.

Used only by bench/live/selftest.py.  It drives the fixture's own MCP server
over stdio exactly as a harness would -- initialize, tools/list, three
tools/call -- so the selftest calibrates the task through the MCP route and not
around it.
"""

import json
import os
import subprocess
import sys

WS = sys.argv[1]

WANTED = ("build-stamp", "owner-group", "release-channel")

with open(os.path.join(WS, ".mcp.json"), encoding="utf-8") as handle:
    config = json.load(handle)["mcpServers"]["vault"]

env = {
    "PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin:/opt/homebrew/bin",
    "PYTHONDONTWRITEBYTECODE": "1",
}
env.update(config.get("env") or {})

server = subprocess.Popen(
    [config["command"]] + list(config.get("args") or []),
    cwd=WS,
    env=env,
    stdin=subprocess.PIPE,
    stdout=subprocess.PIPE,
    text=True,
)


def call(method, params=None, request_id=None):
    message = {"jsonrpc": "2.0", "method": method}
    if params is not None:
        message["params"] = params
    if request_id is not None:
        message["id"] = request_id
    server.stdin.write(json.dumps(message) + "\n")
    server.stdin.flush()
    if request_id is None:
        return None
    return json.loads(server.stdout.readline())


call("initialize", {"protocolVersion": "2024-11-05", "capabilities": {},
                    "clientInfo": {"name": "selftest", "version": "1"}}, 1)
call("notifications/initialized")
listed = call("tools/list", {}, 2)
assert [one["name"] for one in listed["result"]["tools"]] == ["lookup"], listed

lines = []
for index, key in enumerate(WANTED):
    answer = call("tools/call", {"name": "lookup", "arguments": {"key": key}},
                  10 + index)
    blocks = answer["result"]["content"]
    assert not answer["result"].get("isError"), answer
    lines.append("%s=%s\n" % (key, blocks[0]["text"]))

server.stdin.close()
server.wait(timeout=20)

with open(os.path.join(WS, "keys.txt"), "w", encoding="utf-8") as handle:
    handle.write("".join(lines))
