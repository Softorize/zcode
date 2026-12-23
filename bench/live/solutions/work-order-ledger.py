"""Known-good solution for work-order-ledger.

Used only by bench/live/selftest.py.  It applies the orders in order, deciding
each outcome from the state at that step.
"""

import os
import sys

WS = sys.argv[1]
QUEUE = os.path.join(WS, "queue")

ledger = []
for name in sorted(one for one in os.listdir(QUEUE) if one.endswith(".md")):
    fields = {}
    with open(os.path.join(QUEUE, name), encoding="utf-8") as handle:
        for line in handle.read().splitlines():
            for key in ("ACTION", "TARGET", "PAYLOAD"):
                if line.startswith(key + ": "):
                    fields.setdefault(key, line[len(key) + 2:])
    target = os.path.join(WS, fields["TARGET"])
    payload = fields["PAYLOAD"] + "\n"
    exists = os.path.isfile(target)
    if fields["ACTION"] == "create":
        if exists:
            outcome = "skipped"
        else:
            os.makedirs(os.path.dirname(target), exist_ok=True)
            with open(target, "w", encoding="utf-8") as handle:
                handle.write(payload)
            outcome = "done"
    elif fields["ACTION"] == "append":
        if exists:
            with open(target, "a", encoding="utf-8") as handle:
                handle.write(payload)
            outcome = "done"
        else:
            outcome = "skipped"
    else:
        if exists:
            os.remove(target)
            outcome = "done"
        else:
            outcome = "skipped"
    ledger.append("%s: %s\n" % (name[: -len(".md")], outcome))

with open(os.path.join(WS, "LEDGER.md"), "w", encoding="utf-8") as handle:
    handle.write("".join(ledger))
