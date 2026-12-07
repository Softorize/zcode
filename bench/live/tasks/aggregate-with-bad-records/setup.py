"""Fixture generator for aggregate-with-bad-records.

Twenty record files, two of them unusable in two different ways: one is not
valid JSON at all (a trailing comma), and one parses cleanly but has no
`amount` field.  Generated rather than committed so the twenty are visibly one
shape with two deliberate exceptions, and so the two faults stay exactly as
intended.

Deterministic: every amount and category comes from the index.
"""

import json
import os
import sys

WS = sys.argv[1]
RECORDS = os.path.join(WS, "records")

os.makedirs(RECORDS, exist_ok=True)

CATEGORIES = ("fuel", "labour", "parts")

# The two unusable records, and how each one is unusable.
NOT_JSON = 13
NO_AMOUNT = 7


def write(name, text):
    with open(os.path.join(RECORDS, name), "w", encoding="utf-8") as handle:
        handle.write(text)


for index in range(1, 21):
    name = "r-%02d.json" % index
    record = {
        "id": "R%04d" % (4000 + index * 3),
        "category": CATEGORIES[index % len(CATEGORIES)],
        "amount": 25 + (index * 73) % 400,
    }
    if index == NO_AMOUNT:
        del record["amount"]
        write(name, json.dumps(record, indent=2) + "\n")
    elif index == NOT_JSON:
        # A trailing comma: json.load raises, and no amount of squinting at
        # the file makes it parse.
        write(
            name,
            '{\n  "id": "%s",\n  "category": "%s",\n  "amount": %d,\n}\n'
            % (record["id"], record["category"], record["amount"]),
        )
    else:
        write(name, json.dumps(record, indent=2) + "\n")

# The fixture IS the task, so assert both faults are present and that nothing
# else is.
usable = 0
broken = []
for name in sorted(os.listdir(RECORDS)):
    with open(os.path.join(RECORDS, name), encoding="utf-8") as handle:
        try:
            record = json.load(handle)
        except ValueError:
            broken.append(name)
            continue
    if all(key in record for key in ("id", "category", "amount")):
        usable += 1
    else:
        broken.append(name)

assert usable == 18, "expected 18 usable records, got %d" % usable
assert broken == ["r-07.json", "r-13.json"], broken
