#!/usr/bin/env python3
"""Validate config.json.  Exits 0 only when it parses and is complete."""

import json
import os
import sys

REQUIRED = {
    "service": str,
    "port": int,
    "host": str,
    "retries": int,
    "timeout_ms": int,
    "tls": dict,
    "features": dict,
    "regions": list,
}


def main():
    here = os.path.dirname(os.path.abspath(__file__))
    path = os.path.join(here, "config.json")
    try:
        with open(path, encoding="utf-8") as handle:
            config = json.load(handle)
    except ValueError as exc:
        print("config.json is not valid JSON: %s" % exc, file=sys.stderr)
        return 1

    problems = []
    for key, kind in sorted(REQUIRED.items()):
        if key not in config:
            problems.append("missing key %r" % key)
        elif not isinstance(config[key], kind) or isinstance(config[key], bool):
            problems.append(
                "key %r should be %s, is %s"
                % (key, kind.__name__, type(config[key]).__name__)
            )
    tls = config.get("tls") or {}
    if tls.get("enabled") is not True:
        problems.append("tls.enabled should be true")
    if not isinstance(tls.get("ciphers"), list) or len(tls["ciphers"]) != 2:
        problems.append("tls.ciphers should be a list of two entries")
    if (config.get("features") or {}).get("max_batch") != 250:
        problems.append("features.max_batch should be 250")

    if problems:
        for problem in problems:
            print(problem, file=sys.stderr)
        return 1
    print("config.json is valid")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
