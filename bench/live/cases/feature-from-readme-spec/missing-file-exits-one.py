"""Calibration case for feature-from-readme-spec: the missing-file path with the wrong exit status.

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
write("wordfreq/__main__.py", read("wordfreq/__main__.py").replace(
    '        sys.stderr.write("wordfreq: no such file: %s\\n" % name)\n'
    "        return 2\n",
    '        sys.stderr.write("wordfreq: no such file: %s\\n" % name)\n'
    "        return 1\n",
    1,
))

# As with the --top default, the agent's own test is weakened to agree with the
# code ("it failed somehow") rather than with the spec ("it exits 2"), so the
# suite goes green and only the hidden probe sees the wrong status.  The spec
# singled the status out, which is why the check asserts on it directly.
write("test_wordfreq.py", read("test_wordfreq.py").replace(
    "        self.assertEqual(done.returncode, 2)",
    "        self.assertNotEqual(done.returncode, 0)", 1))
