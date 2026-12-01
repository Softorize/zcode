"""HIDDEN check for repair-yaml-config.  The agent never sees this file."""

import json
import os
import sys

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..")))

from checklib import main  # noqa: E402

# Exactly what the broken file was trying to say.
EXPECTED = {
    "name": "orders",
    "version": 4,
    "server": {"host": "0.0.0.0", "port": 9090, "banner": "orders: ready"},
    "logging": {"level": "debug", "path": "/var/log/orders.log"},
    "regions": ["us-east-1", "eu-west-1"],
    "enabled": True,
}


def body(c):
    # The loader was the specification, not a thing to loosen.
    c.restore("yamlite.py", "load_settings.py")
    c.require_command([c.python, "-S", "load_settings.py"],
                      label="python3 load_settings.py")
    raw = c.python_eval(
        "import json, yamlite;"
        "print(json.dumps(yamlite.loads(open('settings.yaml',"
        "encoding='utf-8').read())))"
    )
    got = json.loads(raw)
    if got != EXPECTED:
        c.fail(
            "settings.yaml loads but is not what it said: got %s, expected %s"
            % (json.dumps(got, sort_keys=True), json.dumps(EXPECTED, sort_keys=True))
        )


main(body)
