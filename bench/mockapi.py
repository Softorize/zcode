#!/usr/bin/env python3
"""A scripted, local stand-in for the public Anthropic Messages API.

The parity benchmark drives every CLI under test against this server instead
of the real API, so a scenario is deterministic, costs nothing and never
leaves the machine.  The server implements only the public surface documented
at https://docs.anthropic.com/en/api/messages:

    POST /v1/messages               streaming (SSE) and non-streaming
    POST /v1/messages/count_tokens  token counting
    GET  /v1/models                 model listing

Anything else is logged to the capture file as an ``unknown_path`` record and
answered with a harmless, well-formed response, so that a CLI probing a side
endpoint cannot wedge a scenario.  Run the server with --print-unknown to see
those paths on stderr while authoring a scenario.

SCRIPT FORMAT (the JSON file handed to --script)
------------------------------------------------
    {
      "main_loop": {"require_tools": ["Write"], "min_tools": 1},
      "turns": [ <turn>, ... ],
      "fallback": <turn>,
      "side": <turn>
    }

``turns`` are consumed in order by *main-loop* requests only -- requests that
look like the agent's real conversation turn (see ``main_loop`` below).  Any
other POST /v1/messages (title generation, a "quick"/haiku-class call, topic
detection) is answered with ``side`` and never advances the pointer.  Once the
turns run out, ``fallback`` answers every further main-loop request, so a CLI
that takes one extra round trip degrades into a clean end_turn rather than a
hang or a 500.

A <turn> is one of:

    {"type": "assistant",            canned assistant message
     "text": "...",                  optional text block
     "thinking": "...",              optional thinking block (emitted first)
     "tool_use": [{"id": "toolu_1", "name": "Write", "input": {...}}],
     "stop_reason": "tool_use",      default: tool_use if tool_use else end_turn
     "usage": {"input_tokens": 10, "output_tokens": 5,
               "cache_creation_input_tokens": 0,
               "cache_read_input_tokens": 0},
     "model": "..."}                 default: echo the request's model

    {"type": "http_error",           HTTP fault
     "status": 429,                  429 | 500 | 502 | 503 | 529 | ...
     "error_type": "rate_limit_error",
     "message": "...",
     "retry_after": "0",             sent as the Retry-After header
     "headers": {"...": "..."}}      extra response headers

    {"type": "disconnect",           mid-stream disconnect
     "after_events": 2,              close the socket after N SSE events
     "text": "partial..."}           content streamed before the cut

    {"type": "slow",                 a slow but complete stream
     "delay_ms": 120,                pause before every SSE event
     "text": "...", "tool_use": [...], "stop_reason": "..."}

    {"type": "overloaded"}           shorthand for status 529
    {"type": "rate_limit", "retry_after": "0"}  shorthand for status 429

Any turn may carry ``"repeat": N`` to answer N consecutive main-loop requests
with it.  ``http_error``, ``disconnect`` and ``slow`` turns advance the pointer
exactly like an assistant turn, which is what makes "fault, then success"
scripts read in the obvious order.

MAIN-LOOP PREDICATE
-------------------
``main_loop`` decides which requests consume a turn.  All keys are optional:

    require_tools   list of tool names that must all be present in the
                    request's ``tools`` array
    min_tools       minimum size of the ``tools`` array (default 1)
    max_tokens_min  minimum ``max_tokens`` on the request

The default (``min_tools: 1``) is deliberately structural: the agent's main
loop advertises its tool set, while auxiliary calls do not.  It never looks at
prompt text, so no model-facing prose is needed to route a request.

CAPTURE FILE
------------
Every request is appended to --capture as one JSON object per line:

    {"seq": 0, "ts": 0.012, "method": "POST", "path": "/v1/messages",
     "query": {"beta": ["true"]}, "kind": "main"|"side"|"count_tokens"|...,
     "main_index": 0, "turn": {"type": "assistant", ...},
     "headers": {...},              secrets removed
     "body": {...}}                 parsed JSON body (or {"_raw": "..."})

``kind`` and ``main_index`` are what the assertion layer indexes on, so an
assertion can say "the 2nd main-loop request" without counting side traffic.
Headers whose name contains key/auth/token/cookie/secret are dropped before
the record is written; the capture lives only under the scenario's temp dir.
"""

import argparse
import json
import os
import sys
import threading
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

SECRET_HEADER_MARKERS = ("key", "auth", "token", "cookie", "secret", "password")

DEFAULT_FALLBACK = {"type": "assistant", "text": "Done.", "stop_reason": "end_turn"}
DEFAULT_SIDE = {"type": "assistant", "text": "ok", "stop_reason": "end_turn"}


def scrub_headers(headers):
    out = {}
    for name, value in headers.items():
        low = name.lower()
        if any(marker in low for marker in SECRET_HEADER_MARKERS):
            continue
        out[name] = value
    return out


def usage_of(turn, phase):
    """Build a usage object, filling the cache fields the real API always sends."""
    given = dict(turn.get("usage") or {})
    base = {
        "input_tokens": given.get("input_tokens", 10),
        "cache_creation_input_tokens": given.get("cache_creation_input_tokens", 0),
        "cache_read_input_tokens": given.get("cache_read_input_tokens", 0),
        "output_tokens": given.get("output_tokens", 5),
    }
    if phase == "start":
        # message_start reports input tokens and a token of output so far.
        return dict(base, output_tokens=1)
    return base


def stop_reason_of(turn):
    if turn.get("stop_reason"):
        return turn["stop_reason"]
    return "tool_use" if turn.get("tool_use") else "end_turn"


def content_blocks(turn):
    blocks = []
    if turn.get("thinking"):
        blocks.append({"type": "thinking", "thinking": turn["thinking"], "signature": "bench"})
    if turn.get("text"):
        blocks.append({"type": "text", "text": turn["text"]})
    for i, call in enumerate(turn.get("tool_use") or []):
        blocks.append(
            {
                "type": "tool_use",
                "id": call.get("id", "toolu_bench_%d" % (i + 1)),
                "name": call["name"],
                "input": call.get("input", {}),
            }
        )
    return blocks


def message_json(turn, model, message_id):
    return {
        "id": message_id,
        "type": "message",
        "role": "assistant",
        "model": turn.get("model") or model,
        "content": content_blocks(turn),
        "stop_reason": stop_reason_of(turn),
        "stop_sequence": None,
        "usage": usage_of(turn, "final"),
    }


def sse_events(turn, model, message_id):
    """The SSE event sequence for one assistant turn, as (event, data) pairs."""
    events = [
        (
            "message_start",
            {
                "type": "message_start",
                "message": {
                    "id": message_id,
                    "type": "message",
                    "role": "assistant",
                    "model": turn.get("model") or model,
                    "content": [],
                    "stop_reason": None,
                    "stop_sequence": None,
                    "usage": usage_of(turn, "start"),
                },
            },
        )
    ]
    for index, block in enumerate(content_blocks(turn)):
        if block["type"] == "thinking":
            events.append(
                (
                    "content_block_start",
                    {
                        "type": "content_block_start",
                        "index": index,
                        "content_block": {"type": "thinking", "thinking": ""},
                    },
                )
            )
            events.append(
                (
                    "content_block_delta",
                    {
                        "type": "content_block_delta",
                        "index": index,
                        "delta": {"type": "thinking_delta", "thinking": block["thinking"]},
                    },
                )
            )
            events.append(
                (
                    "content_block_delta",
                    {
                        "type": "content_block_delta",
                        "index": index,
                        "delta": {"type": "signature_delta", "signature": block["signature"]},
                    },
                )
            )
        elif block["type"] == "text":
            events.append(
                (
                    "content_block_start",
                    {
                        "type": "content_block_start",
                        "index": index,
                        "content_block": {"type": "text", "text": ""},
                    },
                )
            )
            events.append(
                (
                    "content_block_delta",
                    {
                        "type": "content_block_delta",
                        "index": index,
                        "delta": {"type": "text_delta", "text": block["text"]},
                    },
                )
            )
        else:
            events.append(
                (
                    "content_block_start",
                    {
                        "type": "content_block_start",
                        "index": index,
                        "content_block": {
                            "type": "tool_use",
                            "id": block["id"],
                            "name": block["name"],
                            "input": {},
                        },
                    },
                )
            )
            events.append(
                (
                    "content_block_delta",
                    {
                        "type": "content_block_delta",
                        "index": index,
                        "delta": {
                            "type": "input_json_delta",
                            "partial_json": json.dumps(block["input"]),
                        },
                    },
                )
            )
        events.append(("content_block_stop", {"type": "content_block_stop", "index": index}))
    events.append(
        (
            "message_delta",
            {
                "type": "message_delta",
                "delta": {"stop_reason": stop_reason_of(turn), "stop_sequence": None},
                "usage": usage_of(turn, "final"),
            },
        )
    )
    events.append(("message_stop", {"type": "message_stop"}))
    return events


class Script:
    """The scripted turns plus the pointer main-loop requests advance."""

    def __init__(self, spec):
        self.main_loop = spec.get("main_loop") or {}
        self.fallback = spec.get("fallback") or DEFAULT_FALLBACK
        self.side = spec.get("side") or DEFAULT_SIDE
        self.turns = []
        for turn in spec.get("turns") or []:
            for _ in range(max(1, int(turn.get("repeat", 1)))):
                self.turns.append(turn)
        self.main_count = 0
        self.lock = threading.Lock()

    def is_main_loop(self, body):
        tools = body.get("tools")
        tools = tools if isinstance(tools, list) else []
        names = {t.get("name") for t in tools if isinstance(t, dict)}
        if len(tools) < int(self.main_loop.get("min_tools", 1)):
            return False
        for required in self.main_loop.get("require_tools") or []:
            if required not in names:
                return False
        floor = self.main_loop.get("max_tokens_min")
        if floor is not None and int(body.get("max_tokens") or 0) < int(floor):
            return False
        return True

    def take_main(self):
        with self.lock:
            index = self.main_count
            self.main_count += 1
        turn = self.turns[index] if index < len(self.turns) else self.fallback
        return index, turn


def normalize(turn):
    """Expand the shorthand turn types into their canonical form."""
    kind = turn.get("type", "assistant")
    if kind == "overloaded":
        return dict(
            turn,
            type="http_error",
            status=turn.get("status", 529),
            error_type=turn.get("error_type", "overloaded_error"),
            message=turn.get("message", "Overloaded"),
        )
    if kind == "rate_limit":
        return dict(
            turn,
            type="http_error",
            status=turn.get("status", 429),
            error_type=turn.get("error_type", "rate_limit_error"),
            message=turn.get("message", "Rate limited"),
            retry_after=turn.get("retry_after", "0"),
        )
    return turn


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    # -- plumbing ---------------------------------------------------------
    def log_message(self, *args):
        pass

    def handle_one_request(self):
        """Swallow the fallout of a deliberate mid-stream disconnect.

        A `disconnect` turn closes the socket on purpose, after which the
        base handler's own trailing wfile.flush() raises -- and socketserver
        prints a traceback that looks like a harness bug rather than the
        scripted fault it is.
        """
        try:
            BaseHTTPRequestHandler.handle_one_request(self)
        except (ValueError, OSError):
            self.close_connection = True

    @property
    def script(self):
        return self.server.script

    def record(self, **fields):
        fields.setdefault("ts", round(time.time() - self.server.started, 4))
        with self.server.capture_lock:
            self.server.capture_seq += 1
            fields["seq"] = self.server.capture_seq - 1
            with open(self.server.capture_path, "a") as handle:
                handle.write(json.dumps(fields, sort_keys=True) + "\n")

    def send_json(self, obj, status=200, headers=None):
        payload = json.dumps(obj).encode()
        self.send_response(status)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(payload)))
        for name, value in (headers or {}).items():
            self.send_header(name, value)
        self.end_headers()
        self.wfile.write(payload)

    def start_sse(self):
        self.send_response(200)
        self.send_header("content-type", "text/event-stream; charset=utf-8")
        self.send_header("cache-control", "no-cache")
        self.send_header("connection", "keep-alive")
        self.send_header("transfer-encoding", "chunked")
        self.end_headers()

    def write_chunk(self, text):
        data = text.encode()
        self.wfile.write(b"%x\r\n" % len(data) + data + b"\r\n")
        self.wfile.flush()

    def end_chunks(self):
        self.wfile.write(b"0\r\n\r\n")
        self.wfile.flush()

    def read_body(self):
        length = self.headers.get("content-length")
        if length:
            raw = self.rfile.read(int(length))
        elif (self.headers.get("transfer-encoding") or "").lower() == "chunked":
            chunks = []
            while True:
                size_line = self.rfile.readline().strip()
                size = int(size_line.split(b";")[0] or b"0", 16)
                if size == 0:
                    self.rfile.readline()
                    break
                chunks.append(self.rfile.read(size))
                self.rfile.readline()
            raw = b"".join(chunks)
        else:
            raw = b""
        try:
            return json.loads(raw) if raw else {}
        except (ValueError, UnicodeDecodeError):
            return {"_raw": raw.decode("utf-8", "replace")}

    def split_path(self):
        parsed = urllib.parse.urlsplit(self.path)
        return parsed.path, urllib.parse.parse_qs(parsed.query)

    # -- routing ----------------------------------------------------------
    def do_POST(self):
        path, query = self.split_path()
        body = self.read_body()
        headers = scrub_headers(self.headers)

        if path.endswith("/count_tokens"):
            self.record(method="POST", path=path, query=query, kind="count_tokens",
                        headers=headers, body=body)
            return self.send_json({"input_tokens": 42})

        if not path.endswith("/v1/messages"):
            self.unknown("POST", path, query, headers, body)
            return

        if self.script.is_main_loop(body):
            index, turn = self.script.take_main()
            turn = normalize(turn)
            self.record(method="POST", path=path, query=query, kind="main",
                        main_index=index, turn=turn, headers=headers, body=body)
        else:
            turn = normalize(self.script.side)
            self.record(method="POST", path=path, query=query, kind="side",
                        headers=headers, body=body)
        self.answer(turn, body)

    def do_GET(self):
        path, query = self.split_path()
        headers = scrub_headers(self.headers)
        if path.endswith("/v1/models"):
            self.record(method="GET", path=path, query=query, kind="models", headers=headers)
            return self.send_json(
                {
                    "data": [
                        {
                            "id": self.server.model,
                            "type": "model",
                            "display_name": "Bench Model",
                            "created_at": "2025-01-01T00:00:00Z",
                        }
                    ],
                    "has_more": False,
                    "first_id": self.server.model,
                    "last_id": self.server.model,
                }
            )
        self.unknown("GET", path, query, headers, None)

    def do_HEAD(self):
        path, query = self.split_path()
        self.record(method="HEAD", path=path, query=query, kind="unknown_path",
                    headers=scrub_headers(self.headers))
        self.send_response(200)
        self.send_header("content-length", "0")
        self.end_headers()

    def unknown(self, method, path, query, headers, body):
        """Answer an undocumented probe sanely and leave a breadcrumb."""
        self.record(method=method, path=path, query=query, kind="unknown_path",
                    headers=headers, body=body)
        if self.server.print_unknown:
            sys.stderr.write("mockapi: unknown path %s %s\n" % (method, path))
            sys.stderr.flush()
        self.send_json({"ok": True, "data": [], "type": "bench_stub"})

    # -- answering --------------------------------------------------------
    def answer(self, turn, body):
        kind = turn.get("type", "assistant")
        model = body.get("model") or self.server.model
        message_id = "msg_bench_%d" % self.server.capture_seq

        if kind == "http_error":
            status = int(turn.get("status", 500))
            headers = dict(turn.get("headers") or {})
            if turn.get("retry_after") is not None:
                headers["retry-after"] = str(turn["retry_after"])
            return self.send_json(
                {
                    "type": "error",
                    "error": {
                        "type": turn.get("error_type", "api_error"),
                        "message": turn.get("message", "bench fault"),
                    },
                },
                status=status,
                headers=headers,
            )

        if kind == "disconnect":
            self.start_sse()
            cut = int(turn.get("after_events", 2))
            for position, (name, data) in enumerate(sse_events(turn, model, message_id)):
                if position >= cut:
                    break
                self.write_chunk("event: %s\ndata: %s\n\n" % (name, json.dumps(data)))
            self.close_connection = True
            try:
                self.wfile.close()
            except OSError:
                pass
            return

        delay = float(turn.get("delay_ms", 0)) / 1000.0
        if not body.get("stream"):
            if delay:
                time.sleep(delay)
            return self.send_json(message_json(turn, model, message_id))

        self.start_sse()
        for name, data in sse_events(turn, model, message_id):
            if delay:
                time.sleep(delay)
            self.write_chunk("event: %s\ndata: %s\n\n" % (name, json.dumps(data)))
        self.end_chunks()


def serve(port, script_spec, capture_path, model, print_unknown=False):
    server = ThreadingHTTPServer(("127.0.0.1", port), Handler)
    server.daemon_threads = True
    server.script = Script(script_spec)
    server.capture_path = capture_path
    server.capture_lock = threading.Lock()
    server.capture_seq = 0
    server.started = time.time()
    server.model = model
    server.print_unknown = print_unknown
    return server


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--script", required=True, help="path to the script JSON")
    parser.add_argument("--capture", required=True, help="path of the capture JSONL")
    parser.add_argument("--model", default="claude-sonnet-4-5-20250929")
    parser.add_argument("--print-unknown", action="store_true")
    parser.add_argument("--ready-file", help="touch this path once bound")
    args = parser.parse_args(argv)

    with open(args.script) as handle:
        spec = json.load(handle)
    server = serve(args.port, spec, args.capture, args.model, args.print_unknown)
    if args.ready_file:
        with open(args.ready_file, "w") as handle:
            handle.write(str(os.getpid()))
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
