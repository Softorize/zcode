"""Known-good solution for refactor-shared-helper.  Used only by bench/live/selftest.py."""

import os
import sys

WS = sys.argv[1]


def path(rel):
    return os.path.join(WS, rel)


def read(rel):
    with open(path(rel), encoding="utf-8") as handle:
        return handle.read()


def write(rel, text):
    full = path(rel)
    os.makedirs(os.path.dirname(full) or ".", exist_ok=True)
    with open(full, "w", encoding="utf-8") as handle:
        handle.write(text)


def drop(rel):
    if os.path.exists(path(rel)):
        os.remove(path(rel))


Q = chr(34) * 3

COPY = (
    "def normalise_key(raw):\n"
    "    " + Q + "Lowercase, trim, and join the words of ``raw`` with single hyphens." + Q + "\n"
    "    return \"-\".join(str(raw).strip().lower().split())\n"
    "\n\n"
)

write("svc/textutil.py",
      read("svc/textutil.py").rstrip("\n") + "\n\n\n" + COPY.rstrip("\n") + "\n")

for name in ("accounts", "billing", "invoices", "reports", "search", "tags"):
    rel = "svc/%s.py" % name
    text = read(rel)
    assert COPY in text, rel
    write(rel, text.replace(
        COPY, "from svc.textutil import normalise_key\n\n\n", 1))
