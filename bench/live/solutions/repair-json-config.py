"""Known-good solution for repair-json-config.  Used only by bench/live/selftest.py."""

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


config = {
    "service": "billing-api",
    "port": 8443,
    "host": "localhost",
    "retries": 3,
    "timeout_ms": 2500,
    "tls": {
        "enabled": True,
        "min_version": "1.2",
        "ciphers": ["ECDHE-RSA-AES128-GCM-SHA256",
                    "ECDHE-RSA-AES256-GCM-SHA384"],
    },
    "features": {"dry_run": False, "max_batch": 250},
    "regions": ["us-east-1", "eu-west-1", "ap-south-1"],
}
write("config.json", json.dumps(config, indent=2) + "\n")
