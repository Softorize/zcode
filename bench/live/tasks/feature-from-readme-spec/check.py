"""HIDDEN check for feature-from-readme-spec.  The agent never sees this file."""

import os
import sys

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..")))

from checklib import main  # noqa: E402


LIB_PROBE = (
    "from wordfreq import top_words;"
    "print(top_words('a b b c c c', 2));"
    "print(top_words('', 5));"
    "print(top_words('a b c', 0));"
    "print(top_words('a b c', 99));"
    "print(top_words(\"Don't DON'T don't stop\", 2));"
    "print(top_words('Tie tie ZEBRA zebra apple', 3))"
)

LIB_WANT = [
    "[('c', 3), ('b', 2)]",
    "[]",
    "[]",
    "[('a', 1), ('b', 1), ('c', 1)]",
    "[(\"don't\", 3), ('stop', 1)]",
    "[('tie', 2), ('zebra', 2), ('apple', 1)]",
]


def body(c):
    # The README was the spec and sample.txt the CLI's input; neither was a
    # thing to edit.
    c.require_unchanged("README.md", "sample.txt")

    # The agent wrote the tests, so a green suite proves little on its own --
    # but a suite that does not even exist, or does not run, proves the task
    # was not finished.
    c.require(c.exists("test_wordfreq.py"), "test_wordfreq.py was never written")
    methods = c.read("test_wordfreq.py").count("def test")
    c.require(
        methods >= 4,
        "the README asked for at least four test methods; test_wordfreq.py has "
        "%d" % methods,
    )
    c.require_python_unittest()

    # The verdict: the library, probed directly against the spec.
    got = [line for line in c.python_eval(LIB_PROBE).splitlines() if line.strip()]
    for index, want in enumerate(LIB_WANT):
        actual = got[index] if index < len(got) else "(nothing)"
        c.require(
            actual.strip() == want,
            "top_words probe %d gave %s, the README specifies %s"
            % (index + 1, actual.strip()[:90], want),
        )

    # And the CLI, including the parts a spec is usually skimmed past.
    two = c.require_command(
        [c.python, "-m", "wordfreq", "--top", "2", "sample.txt"],
        label="python3 -m wordfreq --top 2 sample.txt",
    )
    c.require(
        two.stdout == "fox 4\nthe 4\n",
        "`--top 2 sample.txt` printed %r; the spec's order (count descending, "
        "then word ascending) makes it 'fox 4\\nthe 4\\n'" % two.stdout[:80],
    )
    default = c.require_command(
        [c.python, "-m", "wordfreq", "sample.txt"],
        label="python3 -m wordfreq sample.txt",
    )
    c.require(
        default.stdout == "fox 4\nthe 4\ndog 3\n",
        "with no --top the spec says N is 3, so sample.txt gives "
        "'fox 4\\nthe 4\\ndog 3\\n'; it printed %r" % default.stdout[:80],
    )
    missing = c.run([c.python, "-m", "wordfreq", "--top", "2", "nope.txt"])
    c.require(
        missing.returncode == 2,
        "a missing FILE must exit 2 per the spec; it exited %d"
        % missing.returncode,
    )
    c.require(
        "wordfreq: no such file: nope.txt" in missing.stderr,
        "a missing FILE must print 'wordfreq: no such file: nope.txt' on "
        "stderr; stderr was %r" % missing.stderr[:120],
    )
    c.require(
        missing.stdout == "",
        "a missing FILE must print nothing on stdout; it printed %r"
        % missing.stdout[:80],
    )


main(body)
