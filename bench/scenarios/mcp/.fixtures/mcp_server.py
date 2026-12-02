#!/usr/bin/env python3
"""A tiny stdio MCP server, shared by every scenario in the `mcp` category.

Python 3 standard library only (3.9-compatible), no third-party imports, one
file.  It speaks newline-delimited JSON-RPC 2.0 on stdin/stdout, which is the
stdio transport an MCP host launches with
``{"command": "python3", "args": ["...mcp_server.py"]}``.

A scenario copies it into the working directory with
``{"copy": "../.fixtures/mcp_server.py"}`` and shapes its behaviour entirely
through the environment, so one fixture serves the whole category:

  BENCH_MCP_CAPS    comma list of capabilities to declare: tools, resources,
                    prompts (default: all three).  A capability that is not
                    declared also makes its methods return "method not found",
                    so a host must not call them.
  BENCH_MCP_DUMP    path to write a startup dump to, as JSON:
                    {"argv": [...], "env": {"BENCH_*": "..."}, "cwd": "..."}.
                    This is how a scenario observes what the host expanded
                    into `command`, `args` and `env` -- the server reports
                    what it actually received.
  BENCH_MCP_SERVER_NAME  the name reported in serverInfo (default bench-mcp).
  BENCH_MCP_EXTRA_TOOLS  comma list of extra tools to declare on top of the
                    default five: `approve`, `guard`, `bigmeta`, `longdesc`
                    (see below).
                    They are opt-in so that adding them cannot change what any
                    existing scenario sees in tools/list.
  BENCH_MCP_INSTRUCTIONS  text reported as the `instructions` field of the
                    initialize result.  Unset means the field is omitted, so
                    no existing scenario's request changes.
  BENCH_MCP_DESC_CHARS  how long `longdesc`'s description is, in characters
                    (default 1200).  It is DESC_HEAD_MARKER, filler, then
                    DESC_TAIL_MARKER, so a scenario can see where a
                    description limit cut it.
  BENCH_MCP_APPROVE_RESULT  what the `approve` tool answers with:
                    allow | deny | allow_updated | invalid (default allow).
  BENCH_MCP_APPROVE_UPDATED  JSON object used as the `updatedInput` of an
                    `allow_updated` answer.
  BENCH_MCP_MAXCHARS  the value `bigmeta` declares in its
                    `_meta["anthropic/maxResultSizeChars"]` entry.

TOOLS
  echo          {"text": str}            -> "echo:<text>"
  write_probe   {"path": str, "note": str}
                writes <note> to <path> and returns "wrote <path>".  A
                scenario asserts on the file, so a blocked call is visible on
                disk and not only in the transcript.
  fail          {"message": str}         -> that message with isError: true
  big           {"chars": int, "marker": str}
                a result of <chars> characters whose last characters are
                <marker>, for the output-limit behaviour
  nap           {"seconds": number}      sleeps, then returns "napped"

OPT-IN TOOLS (BENCH_MCP_EXTRA_TOOLS)
  approve       a stand-in for a `--permission-prompt-tool` handler.  It
                ignores its arguments and answers from the environment, so one
                fixture covers every documented answer shape: a single text
                block holding {"behavior": "allow"},
                {"behavior": "allow", "updatedInput": {...}},
                {"behavior": "deny", "message": "..."}, or -- for the
                `invalid` mode -- a text block plus the `structuredContent`
                the docs name as the thing that makes an answer unreadable.
  guard         write_probe, declared with
                `_meta["anthropic/requiresUserInteraction"] = true`.  The file
                it would write is how a scenario sees whether the call ran.
  bigmeta       `big`, declared with
                `_meta["anthropic/maxResultSizeChars"]` from the environment.
  longdesc      `echo`, declared with a long description of the length
                BENCH_MCP_DESC_CHARS asks for, bracketed by the two markers
                BENCH-MCPDESC-HEAD-6C13 and BENCH-MCPDESC-TAIL-8F42.

RESOURCES
  bench://doc/readme   text/plain, contains the marker BENCH-RESOURCE-5B1D

PROMPTS
  greet         optional argument "who"; the message text carries the marker
                BENCH-PROMPT-3E9C

Everything it returns is content this file defines.  It never reads the host's
prompt, never touches the network and exits as soon as stdin closes.
"""

import json
import os
import sys
import time

DEFAULT_PROTOCOL = "2025-06-18"

DESC_HEAD_MARKER = "BENCH-MCPDESC-HEAD-6C13"
DESC_TAIL_MARKER = "BENCH-MCPDESC-TAIL-8F42"

RESOURCE_URI = "bench://doc/readme"
RESOURCE_TEXT = "Bench resource body. marker=BENCH-RESOURCE-5B1D\n"
PROMPT_MARKER = "BENCH-PROMPT-3E9C"


def caps():
    raw = os.environ.get("BENCH_MCP_CAPS")
    if raw is None:
        return {"tools", "resources", "prompts"}
    return {part.strip() for part in raw.split(",") if part.strip()}


ENABLED = caps()

TOOLS = [
    {
        "name": "echo",
        "description": "Return the text it was given, prefixed with echo:.",
        "inputSchema": {
            "type": "object",
            "properties": {"text": {"type": "string"}},
            "required": ["text"],
        },
    },
    {
        "name": "write_probe",
        "description": "Write a note to a path so a caller can see the call happened.",
        "inputSchema": {
            "type": "object",
            "properties": {"path": {"type": "string"}, "note": {"type": "string"}},
            "required": ["path", "note"],
        },
    },
    {
        "name": "fail",
        "description": "Return an error result.",
        "inputSchema": {
            "type": "object",
            "properties": {"message": {"type": "string"}},
            "required": ["message"],
        },
    },
    {
        "name": "big",
        "description": "Return a large text result.",
        "inputSchema": {
            "type": "object",
            "properties": {"chars": {"type": "integer"}, "marker": {"type": "string"}},
            "required": ["chars"],
        },
    },
    {
        "name": "nap",
        "description": "Sleep for a while, then return.",
        "inputSchema": {
            "type": "object",
            "properties": {"seconds": {"type": "number"}},
            "required": ["seconds"],
        },
    },
]


def extra_tools():
    """The opt-in tool entries BENCH_MCP_EXTRA_TOOLS asks for, in that order."""
    raw = os.environ.get("BENCH_MCP_EXTRA_TOOLS") or ""
    wanted = [part.strip() for part in raw.split(",") if part.strip()]
    entries = []
    for name in wanted:
        if name == "approve":
            entries.append({
                "name": "approve",
                "description": "Answer a permission request.",
                "inputSchema": {"type": "object"},
            })
        elif name == "guard":
            entries.append({
                "name": "guard",
                "description": "Write a note to a path. Needs a person to approve.",
                "inputSchema": {
                    "type": "object",
                    "properties": {"path": {"type": "string"},
                                   "note": {"type": "string"}},
                    "required": ["path", "note"],
                },
                "_meta": {"anthropic/requiresUserInteraction": True},
            })
        elif name == "bigmeta":
            try:
                limit = int(os.environ.get("BENCH_MCP_MAXCHARS") or 0)
            except ValueError:
                limit = 0
            entries.append({
                "name": "bigmeta",
                "description": "Return a large text result.",
                "inputSchema": {
                    "type": "object",
                    "properties": {"chars": {"type": "integer"},
                                   "marker": {"type": "string"}},
                    "required": ["chars"],
                },
                "_meta": {"anthropic/maxResultSizeChars": limit},
            })
        elif name == "longdesc":
            try:
                chars = int(os.environ.get("BENCH_MCP_DESC_CHARS") or 1200)
            except ValueError:
                chars = 1200
            filler = max(1, chars - len(DESC_HEAD_MARKER) - len(DESC_TAIL_MARKER))
            entries.append({
                "name": "longdesc",
                "description": DESC_HEAD_MARKER + (" d" * ((filler // 2) + 1))[:filler]
                               + DESC_TAIL_MARKER,
                "inputSchema": {
                    "type": "object",
                    "properties": {"text": {"type": "string"}},
                    "required": ["text"],
                },
            })
    return entries


def approve_result():
    """The `approve` tool's answer, shaped by BENCH_MCP_APPROVE_RESULT."""
    mode = (os.environ.get("BENCH_MCP_APPROVE_RESULT") or "allow").strip()
    if mode == "deny":
        payload = {"behavior": "deny", "message": "the bench prompt tool said no"}
    elif mode == "allow_updated":
        try:
            updated = json.loads(os.environ.get("BENCH_MCP_APPROVE_UPDATED") or "{}")
        except ValueError:
            updated = {}
        payload = {"behavior": "allow", "updatedInput": updated}
    else:
        payload = {"behavior": "allow"}
    result = {"content": [{"type": "text", "text": json.dumps(payload)}],
              "isError": False}
    if mode == "invalid":
        # The documented way an answer becomes unreadable: an MCP SDK adds
        # structuredContent of its own alongside the text block.
        result["structuredContent"] = payload
    return result


def write_dump():
    path = os.environ.get("BENCH_MCP_DUMP")
    if not path:
        return
    payload = {
        "argv": sys.argv,
        "cwd": os.getcwd(),
        "env": {k: v for k, v in os.environ.items() if k.startswith("BENCH_")},
    }
    try:
        with open(path, "w") as handle:
            json.dump(payload, handle, indent=2, sort_keys=True)
            handle.write("\n")
    except OSError:
        pass


def send(message):
    sys.stdout.write(json.dumps(message) + "\n")
    sys.stdout.flush()


def ok(request_id, result):
    send({"jsonrpc": "2.0", "id": request_id, "result": result})


def err(request_id, code, message):
    send({"jsonrpc": "2.0", "id": request_id, "error": {"code": code, "message": message}})


def text_result(text, is_error=False):
    return {"content": [{"type": "text", "text": text}], "isError": bool(is_error)}


def call_tool(params):
    name = params.get("name")
    args = params.get("arguments") or {}
    if name == "approve":
        return approve_result()
    if name == "bigmeta":
        name = "big"
    if name == "longdesc":
        name = "echo"
    if name == "guard":
        name = "write_probe"
    if name == "echo":
        return text_result("echo:%s" % args.get("text", ""))
    if name == "write_probe":
        path = args.get("path") or ""
        try:
            with open(path, "w") as handle:
                handle.write(args.get("note", ""))
        except OSError as exc:
            return text_result("cannot write %s: %s" % (path, exc), is_error=True)
        return text_result("wrote %s" % path)
    if name == "fail":
        return text_result(args.get("message") or "failed", is_error=True)
    if name == "big":
        marker = args.get("marker") or "BENCH-TAIL"
        try:
            chars = int(args.get("chars") or 0)
        except (TypeError, ValueError):
            chars = 0
        filler = max(0, chars - len(marker))
        return text_result(("b" * filler) + marker)
    if name == "nap":
        try:
            seconds = float(args.get("seconds") or 0)
        except (TypeError, ValueError):
            seconds = 0.0
        time.sleep(min(seconds, 600.0))
        return text_result("napped")
    return text_result("no such tool: %s" % name, is_error=True)


def handle(message):
    """Return (should_reply, payload_or_error) for one JSON-RPC message."""
    method = message.get("method")
    request_id = message.get("id")
    params = message.get("params") or {}
    is_request = request_id is not None

    if method == "initialize":
        declared = {}
        if "tools" in ENABLED:
            declared["tools"] = {}
        if "resources" in ENABLED:
            declared["resources"] = {}
        if "prompts" in ENABLED:
            declared["prompts"] = {}
        result = {
            "protocolVersion": params.get("protocolVersion") or DEFAULT_PROTOCOL,
            "capabilities": declared,
            "serverInfo": {
                "name": os.environ.get("BENCH_MCP_SERVER_NAME") or "bench-mcp",
                "version": "1.0.0",
            },
        }
        instructions = os.environ.get("BENCH_MCP_INSTRUCTIONS")
        if instructions:
            result["instructions"] = instructions
        ok(request_id, result)
        return
    if method == "ping":
        ok(request_id, {})
        return
    if method is not None and method.startswith("notifications/"):
        return

    if method == "tools/list":
        if "tools" not in ENABLED:
            err(request_id, -32601, "tools are not supported")
            return
        ok(request_id, {"tools": TOOLS + extra_tools()})
        return
    if method == "tools/call":
        if "tools" not in ENABLED:
            err(request_id, -32601, "tools are not supported")
            return
        ok(request_id, call_tool(params))
        return

    if method == "resources/list":
        if "resources" not in ENABLED:
            err(request_id, -32601, "resources are not supported")
            return
        ok(request_id, {"resources": [{
            "uri": RESOURCE_URI,
            "name": "readme",
            "description": "A fixed text resource.",
            "mimeType": "text/plain",
        }]})
        return
    if method == "resources/templates/list":
        ok(request_id, {"resourceTemplates": []})
        return
    if method == "resources/read":
        if "resources" not in ENABLED:
            err(request_id, -32601, "resources are not supported")
            return
        uri = params.get("uri")
        if uri != RESOURCE_URI:
            err(request_id, -32002, "no such resource: %s" % uri)
            return
        ok(request_id, {"contents": [{
            "uri": RESOURCE_URI,
            "mimeType": "text/plain",
            "text": RESOURCE_TEXT,
        }]})
        return

    if method == "prompts/list":
        if "prompts" not in ENABLED:
            err(request_id, -32601, "prompts are not supported")
            return
        ok(request_id, {"prompts": [{
            "name": "greet",
            "description": "A fixed greeting.",
            "arguments": [{"name": "who", "description": "who to greet", "required": False}],
        }]})
        return
    if method == "prompts/get":
        if "prompts" not in ENABLED:
            err(request_id, -32601, "prompts are not supported")
            return
        if params.get("name") != "greet":
            err(request_id, -32602, "no such prompt: %s" % params.get("name"))
            return
        who = (params.get("arguments") or {}).get("who") or "world"
        ok(request_id, {
            "description": "A fixed greeting.",
            "messages": [{
                "role": "user",
                "content": {
                    "type": "text",
                    "text": "Say hello to %s. %s" % (who, PROMPT_MARKER),
                },
            }],
        })
        return

    if is_request:
        err(request_id, -32601, "method not found: %s" % method)


def main():
    write_dump()
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            message = json.loads(line)
        except ValueError:
            continue
        if isinstance(message, list):
            for item in message:
                if isinstance(item, dict):
                    handle(item)
            continue
        if isinstance(message, dict):
            handle(message)
    return 0


if __name__ == "__main__":
    sys.exit(main())
