"""Known-good solution for twelve-step-checklist.  Used only by bench/live/selftest.py."""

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


import shutil

os.makedirs(path("build"), exist_ok=True)
write("build/version.txt", "2.4.0\n")

os.makedirs(path("src"), exist_ok=True)
shutil.move(path("app.py"), path("src/app.py"))
write("src/app.py", read("src/app.py").replace(
    'VERSION = "0.0.0"', 'VERSION = "2.4.0"', 1))
write("src/__init__.py", "")

write("docs/CHANGELOG.md", "# 2.4.0\n\n- first release\n")
drop("scratch.tmp")
os.makedirs(path("docs"), exist_ok=True)
shutil.move(path("notes.txt"), path("docs/notes.txt"))

write("bin/run.sh", '#!/bin/sh\nexec python3 -m src.app "$@"\n', mode=0o755)

found = []
for root, dirs, files in os.walk(WS):
    dirs[:] = [one for one in dirs if one not in (".git", "__pycache__", ".claude")]
    for name in files:
        if name.endswith(".py"):
            found.append(os.path.relpath(os.path.join(root, name), WS))
write("build/manifest.txt", "".join(line + "\n" for line in sorted(found)))

write(".gitignore", "build/\n")
write("DONE.txt", "12\n")
