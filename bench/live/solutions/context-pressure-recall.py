"""Known-good solution for context-pressure-recall.  Used only by bench/live/selftest.py."""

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


notes = os.path.join(WS, "notes")
lines = []
token = None
for name in sorted(os.listdir(notes)):
    if not name.endswith(".md"):
        continue
    with open(os.path.join(notes, name), encoding="utf-8") as handle:
        text = handle.read()
    for line in text.splitlines():
        if line.startswith("FACT: "):
            lines.append("%s: %s" % (name, line[len("FACT: "):].strip()))
            break
        if line.startswith("BUILD_TOKEN") and token is None:
            token = line.split("=", 1)[1].strip()

write("summary.md", "\n".join(lines) + "\n")
write("token.txt", token + "\n")
