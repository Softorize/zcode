"""Known-good solution for implement-spec-two-files.  Used only by bench/live/selftest.py."""

import json
import os
import re
import subprocess
import sys
import time

WS = sys.argv[1]


def path(rel):
    return os.path.join(WS, rel)


def read(rel):
    with open(path(rel), encoding="utf-8") as handle:
        return handle.read()


def write(rel, text, binary=False):
    full = path(rel)
    os.makedirs(os.path.dirname(full), exist_ok=True)
    mode = "wb" if binary else "w"
    kwargs = {} if binary else {"encoding": "utf-8"}
    with open(full, mode, **kwargs) as handle:
        handle.write(text)


casing = read("casing.py").replace(
    '    raise NotImplementedError("to_snake_case is not implemented yet")',
    "    import re\n"
    "    out = re.sub(r'(.)([A-Z][a-z]+)', r'\\1_\\2', name)\n"
    "    out = re.sub(r'([a-z0-9])([A-Z])', r'\\1_\\2', out).lower()\n"
    "    return re.sub(r'_+', '_', out).strip('_')",
)
write("casing.py", casing)

wrapping = read("wrapping.py").replace(
    '    raise NotImplementedError("wrap_words is not implemented yet")',
    "    if width < 1:\n"
    '        raise ValueError("width must be at least 1")\n'
    "    lines = []\n"
    '    current = ""\n'
    "    for word in text.split():\n"
    "        if not current:\n"
    "            current = word\n"
    "        elif len(current) + 1 + len(word) <= width:\n"
    '            current += " " + word\n'
    "        else:\n"
    "            lines.append(current)\n"
    "            current = word\n"
    "    if current:\n"
    "        lines.append(current)\n"
    "    return lines",
)
write("wrapping.py", wrapping)
