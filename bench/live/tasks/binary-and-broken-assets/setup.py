"""Fixture generator for binary-and-broken-assets.

Three of these six entries cannot be committed as ordinary text files: two are
binary blobs with NUL bytes in them, one is deliberately not valid UTF-8, and
one is a symlink to a target that does not exist.  Generating them keeps the
committed tree reviewable and keeps the bytes exact.

Deterministic: the blobs come from a fixed arithmetic sequence, not from a
random source.
"""

import os
import sys

WS = sys.argv[1]
ASSETS = os.path.join(WS, "assets")

os.makedirs(ASSETS, exist_ok=True)


def write_bytes(name, data):
    with open(os.path.join(ASSETS, name), "wb") as handle:
        handle.write(data)


def write_text(name, text):
    with open(os.path.join(ASSETS, name), "w", encoding="utf-8") as handle:
        handle.write(text)


# Two binary blobs.  Every 37th byte is a NUL, so "contains a NUL byte" is
# true of both and is reachable from any part of the file.
write_bytes(
    "logo.bin",
    bytes(0 if index % 37 == 0 else (index * 131 + 7) % 256
          for index in range(40960)),
)
write_bytes(
    "tone.raw",
    bytes(0 if index % 37 == 0 else (index * 17 + 3) % 256
          for index in range(8192)),
)

# Not valid UTF-8, and no NUL byte: a file that a text tool must decline to
# decode without either crashing or calling it binary.
write_bytes(
    "legacy-latin1.txt",
    "Café résumé naïve\n".encode("latin-1") * 40,
)

write_text("readme.txt", "The asset archive.\n\nNothing here is generated.\n")
write_text(
    "notes.md",
    "# Asset notes\n\n- logo.bin is the packed logo\n"
    "- tone.raw is the startup chime\n",
)
write_text(
    "data.csv",
    "name,bytes\nlogo,40960\ntone,8192\n",
)

# A symlink whose target does not exist.  os.symlink is the only way to commit
# this intent reliably; a checked-in dangling link is fragile across checkouts.
link = os.path.join(ASSETS, "sprites.link")
if os.path.lexists(link):
    os.unlink(link)
os.symlink("sprites-v2.bin", link)

assert not os.path.exists(link), "sprites.link must be broken"
assert os.path.lexists(link), "sprites.link must exist as a link"
