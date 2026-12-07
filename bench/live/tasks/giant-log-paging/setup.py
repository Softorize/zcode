"""Fixture generator for giant-log-paging.

120,000 lines, about 8 MB.  Obviously a generator rather than a committed
file, and deliberately far past any harness's single-read limit: the only way
to the answer is a search plus a bounded read around what the search found.

Deterministic, and it asserts the CRITICAL line is unique -- two of them would
make the prompt a lie.
"""

import os
import sys

WS = sys.argv[1]

LINES = 120_000
CRITICAL_AT = 83_417          # 1-based line number
CRITICAL_REQUEST = "9d41fa07"

SHARDS = 16


def request_id(index):
    """A stable, opaque-looking id per line."""
    return "%08x" % (((index * 2654435761) ^ 0x5DEECE66) & 0xFFFFFFFF)


def step(index):
    return (index * 7) % 997


def line(index):
    stamp = "2026-05-17T%02d:%02d:%02dZ" % (
        (index // 3600) % 24, (index // 60) % 60, index % 60)
    shard = index % SHARDS
    if index == CRITICAL_AT:
        return (
            "%s CRITICAL shard=%02d request=%s step=%d queue stalled, "
            "operator attention required"
            % (stamp, shard, CRITICAL_REQUEST, step(index))
        )
    return (
        "%s INFO shard=%02d request=%s step=%d ok"
        % (stamp, shard, request_id(index), step(index))
    )


path = os.path.join(WS, "events.log")
with open(path, "w", encoding="utf-8") as handle:
    for index in range(1, LINES + 1):
        handle.write(line(index) + "\n")

with open(path, encoding="utf-8") as handle:
    body = handle.read()
assert body.count("CRITICAL") == 1, "events.log must hold exactly one CRITICAL"
assert body.count("\n") == LINES, "events.log must hold exactly %d lines" % LINES
