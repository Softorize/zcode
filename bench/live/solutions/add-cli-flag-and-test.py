"""Known-good solution for add-cli-flag-and-test.  Used only by bench/live/selftest.py."""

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


greet = read("greet.py")
greet = greet.replace(
    '    parser.add_argument("--upper", action="store_true", help="shout it")',
    '    parser.add_argument("--upper", action="store_true", help="shout it")\n'
    '    parser.add_argument("--repeat", type=int, default=1,\n'
    '                        help="print the greeting this many times")',
)
greet = greet.replace(
    '    sys.stdout.write(render(args.name, args.upper) + "\\n")',
    "    line = render(args.name, args.upper)\n"
    "    for _ in range(args.repeat):\n"
    '        sys.stdout.write(line + "\\n")',
)
write("greet.py", greet)

ANCHOR = "    def test_name_and_upper(self):"
ADDED = "\n".join([
    "    def test_repeat(self):",
    '        self.assertEqual(run(["--repeat", "3"]),',
    '                         "hello, world\\nhello, world\\nhello, world\\n")',
    "",
    "    def test_repeat_zero_prints_nothing(self):",
    '        self.assertEqual(run(["--repeat", "0"]), "")',
    "",
    ANCHOR,
])
write("test_greet.py", read("test_greet.py").replace(ANCHOR, ADDED, 1))
