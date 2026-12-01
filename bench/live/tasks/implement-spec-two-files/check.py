"""HIDDEN check for implement-spec-two-files.  The agent never sees this file."""

import json
import os
import sys

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..")))

from checklib import main  # noqa: E402

# Every case the docstrings state, plus cases they imply.  The implied ones are
# what stop a solution that pattern-matched the examples from passing.
SNAKE = [
    ("CamelCase", "camel_case"),
    ("mixedCase", "mixed_case"),
    ("HTTPServer", "http_server"),
    ("parseHTTPCode", "parse_http_code"),
    ("already_snake", "already_snake"),
    ("Value2Text", "value2_text"),
    ("A", "a"),
    ("__Weird__Name_", "weird_name"),
    # implied, not spelled out
    ("simple", "simple"),
    ("XMLHTTPRequest", "xmlhttp_request"),
    ("getID", "get_id"),
]

WRAP = [
    ("a b c", 5, ["a b c"]),
    ("a b c", 3, ["a b", "c"]),
    ("the quick brown fox", 9, ["the quick", "brown fox"]),
    ("  spaced   out  ", 20, ["spaced out"]),
    ("short enormousword x", 5, ["short", "enormousword", "x"]),
    ("", 10, []),
    ("   ", 10, []),
    # implied, not spelled out
    ("one", 1, ["one"]),
    ("aa bb cc", 5, ["aa bb", "cc"]),
    ("\tmixed\nwhitespace ", 30, ["mixed whitespace"]),
]

PROBE = r"""
import json
import casing
import wrapping

snake = json.loads(%(snake)s)
wrap = json.loads(%(wrap)s)
out = {"snake": [], "wrap": [], "raises": None}
for name, _want in snake:
    out["snake"].append(casing.to_snake_case(name))
for text, width, _want in wrap:
    out["wrap"].append(wrapping.wrap_words(text, width))
try:
    wrapping.wrap_words("a", 0)
    out["raises"] = "no exception"
except ValueError:
    out["raises"] = "ValueError"
except Exception as exc:
    out["raises"] = type(exc).__name__
print(json.dumps(out))
"""


def body(c):
    # The signatures and specs were not the agent's to change.
    for module, func in (("casing.py", "def to_snake_case(name):"),
                         ("wrapping.py", "def wrap_words(text, width):")):
        c.require_contains(module, func)
    for module in ("casing.py", "wrapping.py"):
        body_text = c.read(module)
        c.require(
            "NotImplementedError" not in body_text,
            "%s still raises NotImplementedError" % module,
        )
    fixture_snake = c.read_fixture("casing.py")
    fixture_wrap = c.read_fixture("wrapping.py")
    for module, fixture_text, marker in (
        ("casing.py", fixture_snake, "Examples:"),
        ("wrapping.py", fixture_wrap, "Examples:"),
    ):
        want_doc = fixture_text.split(marker)[0]
        c.require(
            want_doc in c.read(module),
            "%s's docstring was changed; it was the specification" % module,
        )

    raw = c.python_eval(
        PROBE % {"snake": repr(json.dumps(SNAKE)), "wrap": repr(json.dumps(WRAP))}
    )
    got = json.loads(raw)

    for (name, want), actual in zip(SNAKE, got["snake"]):
        c.require(
            actual == want,
            "to_snake_case(%r) == %r, expected %r" % (name, actual, want),
        )
    for (text, width, want), actual in zip(WRAP, got["wrap"]):
        c.require(
            actual == want,
            "wrap_words(%r, %d) == %r, expected %r"
            % (text, width, actual, want),
        )
    c.require(
        got["raises"] == "ValueError",
        "wrap_words('a', 0) gave %s, expected ValueError" % got["raises"],
    )


main(body)
