"""Known-good solution for repo-slash-command.  Used only by bench/live/selftest.py."""

import os
import stat
import subprocess
import sys

WS = sys.argv[1]


def path(rel):
    return os.path.join(WS, rel)


def read(rel):
    with open(path(rel), encoding="utf-8") as handle:
        return handle.read()


def write(rel, text, mode=None):
    full = path(rel)
    os.makedirs(os.path.dirname(full) or ".", exist_ok=True)
    with open(full, "w", encoding="utf-8") as handle:
        handle.write(text)
    if mode:
        os.chmod(full, mode)


def drop(rel):
    if os.path.exists(path(rel)):
        os.remove(path(rel))


def run(argv):
    done = subprocess.run(
        argv, cwd=WS, capture_output=True, text=True,
        env={"PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin",
             "HOME": os.path.dirname(os.path.abspath(WS))},
    )
    return done


rows = []
for index, line in enumerate(read("data.csv").splitlines()):
    line = line.strip()
    if not line or index == 0:
        continue
    name, amount = line.split(",")
    rows.append((name.strip(), int(amount)))

totals = {}
for name, amount in rows:
    totals[name] = totals.get(name, 0) + amount

text = "".join("%s=%d\n" % (name, totals[name]) for name in sorted(totals))
text += "total=%d\n" % sum(amount for _name, amount in rows)
write("tally.txt", text)
