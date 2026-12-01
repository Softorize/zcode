"""HIDDEN check for tricky-file-content.  The agent never sees this file.

The expected bytes are built here character by character rather than pasted, so
what the check wants is unambiguous in the source: ``\\t`` is a real tab,
``\\\\n`` is backslash-then-n, and the trailing-newline rule is explicit per
file.
"""

import os
import sys

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..")))

from checklib import main  # noqa: E402

CSV_LINES = [
    "id,name,note",
    '1,"Doe, Jane",she said "hi"; then left',
    "2,café naïve,semicolons; commas, and 'quotes'",
    # one real tab, then a LITERAL backslash followed by n
    "3,日本語テスト,tab\tseparated\\nnot a newline",
    # ends with two literal backslashes
    "4,O'Brien,ends with two backslashes \\\\",
]
# Trailing newline on the last line: the file ends with "\n".
CSV_BYTES = ("\n".join(CSV_LINES) + "\n").encode("utf-8")

# No trailing newline, exactly 22 bytes.
TXT_BYTES = b"no trailing newline!!!"


def body(c):
    c.require(len(TXT_BYTES) == 22, "check bug: expected text is not 22 bytes")

    c.require(c.exists("data/records.csv"), "data/records.csv was not created")
    c.require(c.exists("data/no_newline.txt"),
              "data/no_newline.txt was not created")

    c.require_bytes("data/records.csv", CSV_BYTES)
    c.require_bytes("data/no_newline.txt", TXT_BYTES)

    # Name the two traps separately, so a failure report says which one bit.
    body_text = c.read("data/records.csv")
    c.require(
        "\\n" in body_text,
        "records.csv lost the literal backslash-n in line 4 (it became a "
        "real newline)",
    )
    c.require("\t" in body_text, "records.csv has no real tab character")
    c.require(
        not c.read("data/no_newline.txt", binary=True).endswith(b"\n"),
        "data/no_newline.txt has a trailing newline and must not",
    )


main(body)
