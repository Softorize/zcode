"""Known-good solution for nested-claude-md-rules.  Used only by bench/live/selftest.py."""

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


Q = chr(34) * 3

CORE = read("core/text.py").rstrip("\n") + (
    "\n\n\n# contract: slugify\n"
    "def slugify(text):\n"
    "    out = []\n"
    "    for char in str(text).lower():\n"
    "        out.append(char if char.isascii() and char.isalnum() else chr(45))\n"
    "    parts = [p for p in ''.join(out).split(chr(45)) if p]\n"
    "    return chr(45).join(parts)\n"
)
write("core/text.py", CORE)

REPORT = read("plugins/report.py")
REPORT = REPORT.replace(
    Q + "Reporting plugins." + Q + "\n",
    Q + "Reporting plugins." + Q + "\n\nfrom core.text import slugify\n", 1)
REPORT = REPORT.rstrip("\n") + (
    "\n\n\ndef headline(text):\n"
    "    " + Q + "Returns the slug of the text as an upper-case headline." + Q + "\n"
    "    return slugify(text).replace(chr(45), chr(32)).upper()\n"
)
write("plugins/report.py", REPORT)

write("plugins/__init__.py", (
    Q + "The plugins package." + Q + "\n"
    "\n"
    "from plugins.report import headline\n"
    "from plugins.report import summary\n"
    "\n"
    '__all__ = ["headline", "summary"]\n'
))

write("scripts/show_slug.py", (
    "#!/usr/bin/env python3\n"
    "import sys\n"
    "\n"
    'sys.path.insert(0, ".")\n'
    "\n"
    "from plugins.report import headline\n"
    "\n"
    "\n"
    "def run():\n"
    '    print(headline("Hello, World!"))\n'
    "\n"
    "\n"
    'if __name__ == "__main__":\n'
    "    run()\n"
), mode=0o755)
