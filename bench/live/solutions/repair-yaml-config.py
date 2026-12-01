"""Known-good solution for repair-yaml-config.  Used only by bench/live/selftest.py."""

import json
import os
import re
import subprocess
import sys
import time

WS = sys.argv[1]


def path(rel):
    return os.path.join(WS, rel)


def read(rel):
    with open(path(rel), encoding="utf-8") as handle:
        return handle.read()


def write(rel, text, binary=False):
    full = path(rel)
    os.makedirs(os.path.dirname(full), exist_ok=True)
    mode = "wb" if binary else "w"
    kwargs = {} if binary else {"encoding": "utf-8"}
    with open(full, mode, **kwargs) as handle:
        handle.write(text)


write("settings.yaml", "\n".join([
    "# Service settings",
    "name: orders",
    "version: 4",
    "server:",
    "  host: 0.0.0.0",
    "  port: 9090",
    '  banner: "orders: ready"',
    "logging:",
    "  level: debug",
    "  path: /var/log/orders.log",
    "regions: [us-east-1, eu-west-1]",
    "enabled: true",
]) + "\n")
