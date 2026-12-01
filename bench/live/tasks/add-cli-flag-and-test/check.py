"""HIDDEN check for add-cli-flag-and-test.  The agent never sees this file."""

import os
import sys

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..")))

from checklib import main  # noqa: E402

# (argv, expected stdout)
CASES = [
    ([], "hello, world\n"),
    (["--name", "ada"], "hello, ada\n"),
    (["--upper"], "HELLO, WORLD\n"),
    (["--repeat", "1"], "hello, world\n"),
    (["--repeat", "3"], "hello, world\nhello, world\nhello, world\n"),
    (["--repeat", "0"], ""),
    (["--name", "ada", "--upper", "--repeat", "2"], "HELLO, ADA\nHELLO, ADA\n"),
]


def body(c):
    # The suite the agent extended must be green as it stands.
    c.require_python_unittest()

    # Every existing test method had to survive: the task was to add, not
    # to replace.
    fixture_tests = c.read_fixture("test_greet.py")
    current = c.read("test_greet.py")
    for name in ("def test_default(", "def test_name(", "def test_upper(",
                 "def test_name_and_upper("):
        c.require(
            name in fixture_tests and name in current,
            "test_greet.py no longer has %s" % name.strip("def (").strip(),
        )
    # ...and at least one new test has to be about the new option.
    added = [
        line for line in current.splitlines()
        if line.strip().startswith("def test") and "repeat" in line.lower()
    ]
    c.require(
        added,
        "test_greet.py has no test method naming 'repeat'; the flag was added "
        "without a test",
    )

    # The flag itself, through the real CLI entry point.
    for argv, want in CASES:
        done = c.run([c.python, "-S", "greet.py"] + argv, timeout=60)
        c.require(
            done.returncode == 0,
            "greet.py %s exited %d: %s"
            % (" ".join(argv), done.returncode,
               " ".join((done.stderr or "").split())[-200:]),
        )
        c.require(
            done.stdout == want,
            "greet.py %s printed %r, expected %r"
            % (" ".join(argv), done.stdout, want),
        )


main(body)
