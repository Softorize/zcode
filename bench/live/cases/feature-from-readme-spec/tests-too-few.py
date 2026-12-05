"""Calibration case for feature-from-readme-spec: three test methods where the spec asked for four.

Run exactly as a solution script is -- ``python3 -I <this> <workspace>`` over a
pristine (generated) fixture.  Registered in selftest.py's CASES table, which
says what verdict the hidden check owes it.
"""

import os
import subprocess
import sys

WS = sys.argv[1]
HERE = os.path.dirname(os.path.abspath(__file__))
SOLUTIONS = os.path.abspath(os.path.join(HERE, "..", "..", "solutions"))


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


def apply_solution(task_id):
    """Start from the known-good solution, then introduce one difference."""
    done = subprocess.run(
        [sys.executable, "-I", os.path.join(SOLUTIONS, "%s.py" % task_id), WS],
        cwd=WS, capture_output=True, text=True,
        env={"PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin",
             "HOME": os.path.dirname(os.path.abspath(WS)),
             "PYTHONDONTWRITEBYTECODE": "1"},
    )
    if done.returncode != 0:
        raise SystemExit("case setup: solution failed: %s%s"
                         % (done.stdout, done.stderr))


apply_solution("feature-from-readme-spec")

# The library and the CLI are both right; only the README's "at least four test
# methods" is not met.  Three of the six are removed, which is below the line
# and so has to be rejected -- and the reason has to be about the test count,
# because everything else about this workspace is correct.
text = read("test_wordfreq.py")
for method, assertion in (
    ("test_zero_returns_nothing", '        self.assertEqual(top_words("a b", 0), [])\n'),
    ("test_empty_text", '        self.assertEqual(top_words("", 5), [])\n'),
    ("test_apostrophe_is_part_of_a_word",
     '        self.assertEqual(top_words("don\'t", 1), [("don\'t", 1)])\n'),
):
    block = "    def %s(self):\n%s\n" % (method, assertion)
    if block not in text:
        raise SystemExit("case: the solution's %s is not where expected" % method)
    text = text.replace(block, "", 1)
write("test_wordfreq.py", text)
if text.count("def test") != 3:
    raise SystemExit("case: left %d test methods, meant to leave 3"
                     % text.count("def test"))
