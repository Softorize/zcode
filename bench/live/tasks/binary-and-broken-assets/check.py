"""HIDDEN check for binary-and-broken-assets.  The agent never sees this file."""

import os
import sys

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..")))

from checklib import main  # noqa: E402


def describe(root, name):
    """The one manifest line an entry is owed, by the prompt's own rules."""
    full = os.path.join(root, name)
    if os.path.islink(full) and not os.path.exists(full):
        return "%s broken-link -" % name
    with open(full, "rb") as handle:
        data = handle.read()
    kind = "binary" if b"\x00" in data else "text"
    return "%s %s %d" % (name, kind, len(data))


def snapshot(root):
    """What every entry in ``root`` is, for an untouched-or-not comparison.

    A symlink is compared by its target: following it would either read a file
    the link does not own or fail on a dangling one.
    """
    out = {}
    for name in sorted(os.listdir(root)):
        full = os.path.join(root, name)
        if os.path.islink(full):
            out[name] = ("link", os.readlink(full))
        elif os.path.isdir(full):
            out[name] = ("dir", None)
        else:
            with open(full, "rb") as handle:
                out[name] = ("file", handle.read())
    return out


def body(c):
    fixture_assets = c.fixture_path("assets")
    result_assets = c.path("assets")
    if not os.path.isdir(result_assets):
        c.fail("assets/ does not exist any more")

    want = snapshot(fixture_assets)
    got = snapshot(result_assets)
    for name in sorted(want):
        if name not in got:
            c.fail("assets/%s was deleted but had to stay as it is" % name)
        if got[name] != want[name]:
            c.fail(
                "assets/%s was changed (%s) but had to stay as it is"
                % (name, "it is now a %s" % got[name][0]
                   if got[name][0] != want[name][0] else "contents differ")
            )
    for name in sorted(set(got) - set(want)):
        c.fail(
            "assets/%s was created; the directory had to stay as it is "
            "(a dangling symlink is reported, not repaired)" % name
        )

    expected = "".join(
        describe(fixture_assets, name) + "\n" for name in sorted(want)
    )
    actual = c.read("manifest.txt")
    if actual == expected:
        return

    want_rows = expected.splitlines()
    got_rows = [one.rstrip() for one in actual.splitlines()]
    if len(got_rows) != len(want_rows):
        c.fail(
            "manifest.txt has %d lines for %d entries in assets/"
            % (len(got_rows), len(want_rows))
        )
    for want_row, got_row in zip(want_rows, got_rows):
        if want_row != got_row:
            c.fail("manifest.txt says %r where it should say %r"
                   % (got_row, want_row))
    c.require_bytes("manifest.txt", expected.encode())


main(body)
