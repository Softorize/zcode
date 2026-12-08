"""Fixture generator for three-sources-one-number.

Three independent trees of 150 files each.  A generator rather than 450
committed files: they are near-identical by design, so reading them in a diff
would tell nobody anything, and the point of the task is that only a search
finds the three that matter.

Deterministic, and it asserts each marker occurs exactly once (or, for the
`held` files, exactly HELD_COUNT times) before it finishes -- a generator that
quietly produced two ALERT lines would make the hidden check unanswerable.
"""

import os
import sys

WS = sys.argv[1]

PER_TREE = 150

ALERT_CODE = 4817
ALERT_FILE = ("g07", "l04.log")
ALERT_LINE = 11

HELD_COUNT = 23
# 23 positions out of 150, spread so no arithmetic rule gives them away.
HELD = (3, 7, 11, 18, 24, 29, 33, 41, 46, 52, 58, 63, 71, 78, 84, 90,
        97, 103, 112, 119, 126, 134, 141)

CRITICAL_TICKET = 88
CRITICAL_IMPACT = 1064

WORKERS = ("alder", "birch", "cedar", "dogwood", "elm", "fir", "gum",
           "hazel", "iroko", "juniper")
SKUS = ("bolt", "clamp", "dowel", "flange", "gasket", "hinge", "jig",
        "keeper", "latch", "mount")


def write(rel, text):
    full = os.path.join(WS, rel)
    os.makedirs(os.path.dirname(full) or ".", exist_ok=True)
    with open(full, "w", encoding="utf-8") as handle:
        handle.write(text)


def build_logs():
    """15 groups x 10 files of 20 log lines; one of the 3,000 lines is the ALERT."""
    for group in range(15):
        for index in range(10):
            name = "l%02d.log" % index
            rel = os.path.join("logs", "g%02d" % group, name)
            lines = []
            for step in range(20):
                worker = WORKERS[(group * 7 + index * 3 + step) % len(WORKERS)]
                day = 1 + ((group + index + step) % 28)
                if ("g%02d" % group, name) == ALERT_FILE and step == ALERT_LINE:
                    lines.append(
                        "2026-04-%02d ALERT worker=%s code=%d queue drained twice"
                        % (day, worker, ALERT_CODE)
                    )
                else:
                    lines.append(
                        "2026-04-%02d INFO worker=%s step=%d ok"
                        % (day, worker, step)
                    )
            write(rel, "\n".join(lines) + "\n")


def build_inventory():
    for index in range(PER_TREE):
        sku = SKUS[index % len(SKUS)]
        status = "held" if index in HELD else "ok"
        write(
            os.path.join("inventory", "part-%03d.txt" % index),
            "SKU: %s-%03d\nSTATUS: %s\nUNITS: %d\nBIN: %s\n"
            % (sku, index, status, 40 + (index * 13) % 500,
               chr(ord("A") + index % 26)),
        )


def build_tickets():
    for index in range(PER_TREE):
        if index == CRITICAL_TICKET:
            severity, impact = "critical", CRITICAL_IMPACT
        else:
            severity = ("minor", "major")[index % 2]
            impact = 10 + (index * 7) % 90
        write(
            os.path.join("tickets", "t%03d.md" % index),
            "# Ticket %03d\n\nSEVERITY: %s\nIMPACT: %d\nOWNER: %s\n\n"
            "Raised by the nightly sweep.\n"
            % (index, severity, impact, WORKERS[index % len(WORKERS)]),
        )


def count(needle, tree):
    hits = 0
    for root, _dirs, files in os.walk(os.path.join(WS, tree)):
        for name in sorted(files):
            with open(os.path.join(root, name), encoding="utf-8") as handle:
                hits += handle.read().count(needle)
    return hits


build_logs()
build_inventory()
build_tickets()

# The fixture IS the task, so its three answers are asserted here rather than
# assumed.  A second ALERT line would make the prompt a lie.
assert count("ALERT", "logs") == 1, "logs/ must hold exactly one ALERT line"
assert count("STATUS: held", "inventory") == HELD_COUNT, "wrong held count"
assert count("SEVERITY: critical", "tickets") == 1, "one critical ticket only"
