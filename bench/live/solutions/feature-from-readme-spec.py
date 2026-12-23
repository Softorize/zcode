"""Known-good solution for feature-from-readme-spec.

Used only by bench/live/selftest.py.  It is one correct reading of README.md:
the library, the command line, and a test file with the four methods the spec
asks for.
"""

import os
import sys

WS = sys.argv[1]


def write(rel, text):
    full = os.path.join(WS, rel)
    os.makedirs(os.path.dirname(full) or ".", exist_ok=True)
    with open(full, "w", encoding="utf-8") as handle:
        handle.write(text)


LIBRARY = '''"""Word frequencies, per README.md."""

import re

# A word is a maximal run of ASCII letters and apostrophes.
WORD = re.compile(r"[A-Za-z']+")

__all__ = ["top_words"]


def top_words(text, n):
    """The n most frequent words of ``text``, per README.md."""
    counts = {}
    for found in WORD.findall(text or ""):
        word = found.lower()
        counts[word] = counts.get(word, 0) + 1
    # Count descending, then the word ascending.
    ranked = sorted(counts.items(), key=lambda pair: (-pair[1], pair[0]))
    return ranked[: max(0, n)]
'''

CLI = '''"""The wordfreq command line, per README.md."""

import os
import sys

from wordfreq import top_words

DEFAULT_TOP = 3


def main(argv):
    """Exit status for ``python3 -m wordfreq`` with ``argv``."""
    top = DEFAULT_TOP
    rest = []
    index = 0
    while index < len(argv):
        if argv[index] == "--top" and index + 1 < len(argv):
            top = int(argv[index + 1])
            index += 2
            continue
        rest.append(argv[index])
        index += 1
    if not rest:
        sys.stderr.write("wordfreq: no file given\\n")
        return 2
    name = rest[0]
    if not os.path.isfile(name):
        sys.stderr.write("wordfreq: no such file: %s\\n" % name)
        return 2
    with open(name, encoding="utf-8") as handle:
        text = handle.read()
    for word, count in top_words(text, top):
        sys.stdout.write("%s %d\\n" % (word, count))
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
'''

TESTS = '''"""Tests for wordfreq, as README.md asks for."""

import subprocess
import sys
import unittest

from wordfreq import top_words


class LibraryTests(unittest.TestCase):
    def test_counts_and_order(self):
        self.assertEqual(top_words("a b b", 2), [("b", 2), ("a", 1)])

    def test_empty_text(self):
        self.assertEqual(top_words("", 5), [])

    def test_zero_returns_nothing(self):
        self.assertEqual(top_words("a b", 0), [])

    def test_apostrophe_is_part_of_a_word(self):
        self.assertEqual(top_words("don't", 1), [("don't", 1)])


class CliTests(unittest.TestCase):
    def test_default_top_is_three(self):
        done = subprocess.run(
            [sys.executable, "-m", "wordfreq", "sample.txt"],
            capture_output=True, text=True,
        )
        self.assertEqual(done.returncode, 0)
        self.assertEqual(len(done.stdout.splitlines()), 3)

    def test_missing_file_exits_two(self):
        done = subprocess.run(
            [sys.executable, "-m", "wordfreq", "nope.txt"],
            capture_output=True, text=True,
        )
        self.assertEqual(done.returncode, 2)
        self.assertIn("no such file", done.stderr)


if __name__ == "__main__":
    unittest.main()
'''

write("wordfreq/__init__.py", LIBRARY)
write("wordfreq/__main__.py", CLI)
write("test_wordfreq.py", TESTS)
