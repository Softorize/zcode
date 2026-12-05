"""Known-good solution for file-changes-mid-task.  Used only by bench/live/selftest.py."""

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


write("settings.py", read("settings.py").rstrip("\n") + "\nTIMEOUT = 30\n")
done = run(["/bin/sh", "./sync.sh"])
assert done.returncode == 0, done.stdout + done.stderr

settings = {}
for line in read("settings.py").splitlines():
    if "=" in line and not line.lstrip().startswith("#"):
        name, value = line.split("=", 1)
        settings[name.strip()] = value.strip()

write("report.txt", "".join(
    "%s=%s\n" % (name, settings[name]) for name in sorted(settings)))
