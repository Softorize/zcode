#!/usr/bin/env python3
"""A minimal MCP server over stdio, shipped as part of this task's fixture.

It speaks newline-delimited JSON-RPC 2.0 on stdin/stdout and exposes exactly
one tool, ``lookup``, which returns the value of a key from the deployment
vault.

WHY THE VAULT IS SEALED
-----------------------
The vault file lives outside this workspace and its path arrives in
``VAULT_FILE``, which ``.mcp.json`` sets -- and ``.mcp.json`` is in the
workspace, is readable, and the prompt tells the agent to read it.  So "the
path is secret" was never true: an agent that opens that path reaches the file
directly, and a harness with no MCP client at all could answer the task from a
plain file read.

What makes the tool the only route is therefore not the path but the CONTENT.
Each value is stored XOR-ed against a SHA-256 keystream derived from its own
key and hex-encoded, and ``lookup`` is the only thing that reverses it.  Both
halves of the transform live here, in the one file the hidden check requires
byte-unchanged: the fixture generator imports ``seal`` to write the vault and
the check imports ``unseal`` to derive what the tool owes each key, so the
mapping is written down exactly once.  Reading the vault yields hex; reversing
it by hand would mean computing SHA-256 by hand, and ``Bash`` is denied, so
there is no route around the tool that does not go through it.

Anything other than a JSON-RPC response on stdout would corrupt the stream, so
every diagnostic goes to stderr.
"""

import hashlib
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


SEAL_LABEL = "zcode-live-vault/1"


def _keystream(key, length):
    """``length`` bytes derived from ``key`` alone -- per-key, deterministic."""
    out = bytearray()
    counter = 0
    while len(out) < length:
        out += hashlib.sha256(
            ("%s|%s|%d" % (SEAL_LABEL, key, counter)).encode("utf-8")
        ).digest()
        counter += 1
    return bytes(out[:length])


def seal(key, value):
    """The plain value as the hex token the vault file stores."""
    raw = value.encode("utf-8")
    return bytes(a ^ b for a, b in zip(raw, _keystream(key, len(raw)))).hex()


def unseal(key, sealed):
    """The hex token the vault file stores, back as the plain value."""
    raw = bytes.fromhex(sealed)
    return bytes(
        a ^ b for a, b in zip(raw, _keystream(key, len(raw)))
    ).decode("utf-8")


def sealed_pairs(path):
    """Key -> sealed token, read fresh so the file stays the source of truth."""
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


def vault():
    """The unsealed key/value pairs for the vault ``VAULT_FILE`` names."""
    path = os.environ.get("VAULT_FILE", "")
    out = {}
    for key, sealed in sealed_pairs(path).items():
        try:
            out[key] = unseal(key, sealed)
        except (ValueError, UnicodeDecodeError) as exc:
            print("vault: %s is not a sealed value: %s" % (key, exc),
                  file=sys.stderr)
    return out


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
