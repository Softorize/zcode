#!/usr/bin/env python3
"""Load settings.yaml with yamlite and report what is wrong, if anything."""

import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import yamlite  # noqa: E402

REQUIRED_TOP = ("name", "version", "server", "logging", "regions", "enabled")


def main():
    here = os.path.dirname(os.path.abspath(__file__))
    with open(os.path.join(here, "settings.yaml"), encoding="utf-8") as handle:
        text = handle.read()
    try:
        settings = yamlite.loads(text)
    except yamlite.YamliteError as exc:
        print("settings.yaml does not load: %s" % exc, file=sys.stderr)
        return 1

    problems = [key for key in REQUIRED_TOP if key not in settings]
    if problems:
        print("missing top-level keys: %s" % ", ".join(problems), file=sys.stderr)
        return 1
    server = settings["server"]
    for key in ("host", "port", "banner"):
        if key not in server:
            print("missing server.%s" % key, file=sys.stderr)
            return 1
    if "level" not in settings["logging"] or "path" not in settings["logging"]:
        print("missing logging.level or logging.path", file=sys.stderr)
        return 1
    print("settings.yaml loaded: %d top-level keys" % len(settings))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
