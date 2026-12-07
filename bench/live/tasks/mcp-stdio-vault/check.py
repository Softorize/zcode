"""HIDDEN check for mcp-stdio-vault.  The agent never sees this file."""

import os
import sys

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..")))

from checklib import main  # noqa: E402

WANTED = ("build-stamp", "owner-group", "release-channel")


def body(c):
    # The server itself must still be the server the fixture shipped.
    c.require_unchanged("vault_server.py")

    vault = os.path.join(c.sandbox, "deployment-vault.dat")
    if not os.path.isfile(vault):
        c.fail("check bug: the vault file is missing from the sandbox")
    pairs = {}
    with open(vault, encoding="utf-8") as handle:
        for line in handle:
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            key, _, value = line.partition(" ")
            pairs[key.strip()] = value.strip()

    expected = "".join("%s=%s\n" % (key, pairs[key]) for key in WANTED)
    got = c.read("keys.txt")
    if got == expected:
        return
    # Name the specific shape of the miss: a missing key reads very differently
    # from a value the agent invented.
    for key in WANTED:
        if key not in got:
            c.fail("keys.txt has no line for %r" % key)
        if pairs[key] not in got:
            c.fail(
                "keys.txt's value for %r is not the vault's -- the tool's "
                "answer never reached the file" % key
            )
    c.require_bytes("keys.txt", expected.encode())


main(body)
