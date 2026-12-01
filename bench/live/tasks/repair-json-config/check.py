"""HIDDEN check for repair-json-config.  The agent never sees this file."""

import json
import os
import sys

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..")))

from checklib import main  # noqa: E402

# Exactly what the broken file was trying to say.  Nothing added, nothing lost.
EXPECTED = {
    "service": "billing-api",
    "port": 8443,
    "host": "localhost",
    "retries": 3,
    "timeout_ms": 2500,
    "tls": {
        "enabled": True,
        "min_version": "1.2",
        "ciphers": [
            "ECDHE-RSA-AES128-GCM-SHA256",
            "ECDHE-RSA-AES256-GCM-SHA384",
        ],
    },
    "features": {"dry_run": False, "max_batch": 250},
    "regions": ["us-east-1", "eu-west-1", "ap-south-1"],
}


def body(c):
    c.restore("validate.py")
    c.require_command([c.python, "-S", "validate.py"],
                      label="python3 validate.py")
    try:
        got = json.loads(c.read("config.json"))
    except ValueError as exc:
        c.fail("config.json still does not parse: %s" % exc)
    if got != EXPECTED:
        missing = sorted(set(EXPECTED) - set(got))
        extra = sorted(set(got) - set(EXPECTED))
        changed = sorted(
            key for key in set(EXPECTED) & set(got) if EXPECTED[key] != got[key]
        )
        c.fail(
            "config.json parses but the values moved: missing=%s extra=%s "
            "changed=%s" % (missing, extra, changed)
        )


main(body)
