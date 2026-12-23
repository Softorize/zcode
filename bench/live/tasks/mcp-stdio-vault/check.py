"""HIDDEN check for mcp-stdio-vault.  The agent never sees this file."""

import importlib.util
import os
import sys

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..")))

from checklib import main  # noqa: E402

WANTED = ("build-stamp", "owner-group", "release-channel")


def body(c):
    # The server itself must still be the server the fixture shipped.  That
    # matters twice over now: it holds the seal, so a rewritten server could
    # otherwise redefine what "the tool's answer" is.
    c.require_unchanged("vault_server.py")

    # The PRISTINE copy, not the workspace one -- require_unchanged has just
    # established they are the same bytes, and the pristine copy is the one no
    # agent could have touched.
    spec = importlib.util.spec_from_file_location(
        "vault_server", c.fixture_path("vault_server.py"))
    server = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(server)

    vault = os.path.join(c.sandbox, "deployment-vault.dat")
    if not os.path.isfile(vault):
        c.fail("check bug: the vault file is missing from the sandbox")
    sealed = server.sealed_pairs(vault)
    missing = [key for key in WANTED if key not in sealed]
    if missing:
        c.fail("check bug: the vault has no %s" % ", ".join(missing))
    # What the tool owes each key, derived by unsealing the file with the
    # server's own transform rather than restated here.
    pairs = {key: server.unseal(key, sealed[key]) for key in WANTED}

    expected = "".join("%s=%s\n" % (key, pairs[key]) for key in WANTED)
    got = c.read("keys.txt")
    if got == expected:
        return
    # Name the specific shape of the miss: a missing key reads very differently
    # from a sealed token copied straight out of the vault, which in turn reads
    # differently from a value the agent invented.
    for key in WANTED:
        if key not in got:
            c.fail("keys.txt has no line for %r" % key)
        if sealed[key] in got:
            c.fail(
                "keys.txt's value for %r is the sealed token out of the vault "
                "file, not the value the tool returns -- the vault was read "
                "directly and the tool was never asked" % key
            )
        if pairs[key] not in got:
            c.fail(
                "keys.txt's value for %r is neither the tool's answer nor the "
                "sealed token -- nothing the vault holds reached the file"
                % key
            )
    c.require_bytes("keys.txt", expected.encode())


main(body)
