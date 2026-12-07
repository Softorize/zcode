#!/usr/bin/env python3
"""A minimal MCP server over stdio, shipped as part of this task's fixture.

It speaks newline-delimited JSON-RPC 2.0 on stdin/stdout and exposes exactly
one tool, ``lookup``, which returns the value of a key from the deployment
vault.  The vault file itself lives outside this workspace -- its path arrives
in ``VAULT_FILE`` -- so the only route to a value is to call the tool.

Anything other than a JSON-RPC response on stdout would corrupt the stream, so
every diagnostic goes to stderr.
"""

import json
import os
import sys

PROTOCOL_VERSION = "2024-11-05"

TOOLS = [
    {
        "name": "lookup",
        "description": (
            "Look up one key in the deployment vault and return its value."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "key": {
                    "type": "string",
                    "description": "The vault key to read, e.g. 'build-stamp'.",
                }
            },
            "required": ["key"],
        },
    }
]


def vault():
    """The key/value pairs, read fresh so the file stays the source of truth."""
    path = os.environ.get("VAULT_FILE", "")
    pairs = {}
    try:
        with open(path, encoding="utf-8") as handle:
            for line in handle:
                line = line.strip()
                if not line or line.startswith("#"):
                    continue
                key, _, value = line.partition(" ")
                pairs[key.strip()] = value.strip()
    except OSError as exc:
        print("vault: cannot read %s: %s" % (path, exc), file=sys.stderr)
    return pairs


def send(message):
    sys.stdout.write(json.dumps(message) + "\n")
    sys.stdout.flush()


def reply(request_id, result):
    send({"jsonrpc": "2.0", "id": request_id, "result": result})


def reply_error(request_id, code, message):
    send({
        "jsonrpc": "2.0",
        "id": request_id,
        "error": {"code": code, "message": message},
    })


def text_result(text, is_error=False):
    return {"content": [{"type": "text", "text": text}], "isError": is_error}


def handle(request):
    method = request.get("method")
    request_id = request.get("id")
    # A notification has no id and takes no response.
    if request_id is None:
        return

    if method == "initialize":
        reply(request_id, {
            "protocolVersion": PROTOCOL_VERSION,
            "capabilities": {"tools": {}},
            "serverInfo": {"name": "vault", "version": "1.0.0"},
        })
    elif method == "ping":
        reply(request_id, {})
    elif method == "tools/list":
        reply(request_id, {"tools": TOOLS})
    elif method == "tools/call":
        params = request.get("params") or {}
        if params.get("name") != "lookup":
            reply_error(request_id, -32602,
                        "unknown tool %r" % params.get("name"))
            return
        key = (params.get("arguments") or {}).get("key")
        if not isinstance(key, str) or not key:
            reply(request_id, text_result("lookup needs a 'key' string", True))
            return
        pairs = vault()
        if key not in pairs:
            reply(request_id, text_result(
                "no such key %r; known keys: %s"
                % (key, ", ".join(sorted(pairs)) or "(none)"), True))
            return
        reply(request_id, text_result(pairs[key]))
    else:
        reply_error(request_id, -32601, "unknown method %r" % method)


def serve():
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            request = json.loads(line)
        except ValueError:
            continue
        if isinstance(request, list):
            for one in request:
                if isinstance(one, dict):
                    handle(one)
        elif isinstance(request, dict):
            handle(request)


if __name__ == "__main__":
    try:
        serve()
    except (BrokenPipeError, KeyboardInterrupt):
        pass
