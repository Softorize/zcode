"""HIDDEN check for implement-spec-two-files.  The agent never sees this file."""

import ast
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

# The two things the task put out of bounds: "do not change any docstring or
# signature".  Each entry is (module, function name).
SPEC = (
    ("casing.py", "to_snake_case"),
    ("wrapping.py", "wrap_words"),
)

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


def _parse(c, rel, text, label):
    try:
        return ast.parse(text, filename=rel)
    except SyntaxError as exc:
        if label == "fixture":
            c.fail("check bug: the fixture's %s does not parse: %s" % (rel, exc))
        c.fail("%s does not parse as Python: %s" % (rel, exc))


def _top_level_function(c, rel, tree, name, label):
    """The one top-level ``def name`` in a parsed module, or a failure."""
    found = [
        node for node in tree.body
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef))
        and node.name == name
    ]
    if label == "fixture":
        c.require(
            len(found) == 1,
            "check bug: the fixture's %s does not define exactly one "
            "top-level %s" % (rel, name),
        )
        return found[0]
    c.require(
        found,
        "%s no longer defines a top-level function named %s, so its "
        "signature is not the one the specification gave" % (rel, name),
    )
    c.require(
        len(found) == 1,
        "%s defines %s %d times at the top level; only the specified one may "
        "exist, so its signature is ambiguous" % (rel, name, len(found)),
    )
    return found[0]


def _render_signature(node):
    """A readable rendering of a def's parameter list, for a failure line."""
    args = node.args
    positional = list(getattr(args, "posonlyargs", [])) + list(args.args)
    # Defaults bind to the TAIL of the positional list.
    pad = len(positional) - len(args.defaults)
    parts = []
    for index, one in enumerate(positional):
        if index >= pad:
            parts.append("%s=..." % one.arg)
        else:
            parts.append(one.arg)
        if getattr(args, "posonlyargs", []) and index == len(args.posonlyargs) - 1:
            parts.append("/")
    if args.vararg is not None:
        parts.append("*" + args.vararg.arg)
    elif args.kwonlyargs:
        parts.append("*")
    for one, default in zip(args.kwonlyargs, args.kw_defaults):
        parts.append(one.arg if default is None else "%s=..." % one.arg)
    if args.kwarg is not None:
        parts.append("**" + args.kwarg.arg)
    prefix = "async def " if isinstance(node, ast.AsyncFunctionDef) else "def "
    return "%s%s(%s)" % (prefix, node.name, ", ".join(parts))


def _signature_key(node):
    """Everything about a signature that must not move.

    ``ast.dump`` of the argument node covers names, order, positional-only and
    keyword-only placement, ``*args``/``**kwargs``, annotations and the shape
    of every default -- and, with ``include_attributes`` left off, nothing
    about line numbers or formatting.  Both sides are dumped by this same
    interpreter, so the rendering is directly comparable.
    """
    return (type(node).__name__, node.name, ast.dump(node.args))


def body(c):
    for module, func in SPEC:
        produced = c.read(module)
        fixture_text = c.read_fixture(module)

        produced_tree = _parse(c, module, produced, "produced")
        fixture_tree = _parse(c, module, fixture_text, "fixture")

        # The module docstring is part of the specification text too.
        want_module_doc = ast.get_docstring(fixture_tree, clean=False)
        got_module_doc = ast.get_docstring(produced_tree, clean=False)
        c.require(
            got_module_doc == want_module_doc,
            "%s's module docstring was changed (%r, expected %r); the task "
            "said not to change any docstring" % (
                module, got_module_doc, want_module_doc,
            ),
        )

        want_node = _top_level_function(c, module, fixture_tree, func, "fixture")
        got_node = _top_level_function(c, module, produced_tree, func, "produced")

        # The signature, compared structurally rather than as a line of text,
        # so that adding an import or a helper elsewhere in the file is not
        # mistaken for an edit to the signature.
        c.require(
            _signature_key(got_node) == _signature_key(want_node),
            "%s's signature was changed: %s, expected %s; the task said not "
            "to change any signature" % (
                module,
                _render_signature(got_node),
                _render_signature(want_node),
            ),
        )

        # The specification itself: the function's docstring, whole and exact.
        # Only the docstring -- not the file prefix that happens to surround
        # it -- so a legal top-level addition cannot read as a spec edit.
        want_doc = ast.get_docstring(want_node, clean=False)
        c.require(
            want_doc is not None,
            "check bug: the fixture's %s has no docstring to protect" % func,
        )
        got_doc = ast.get_docstring(got_node, clean=False)
        c.require(
            got_doc is not None,
            "%s: %s no longer has a docstring, and that docstring was the "
            "specification" % (module, func),
        )
        if got_doc != want_doc:
            c.fail(
                "%s: %s's docstring was changed, and it was the "
                "specification -- %s" % (
                    module, func, _describe_doc_edit(want_doc, got_doc),
                )
            )

        c.require(
            "NotImplementedError" not in produced,
            "%s still raises NotImplementedError" % module,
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


def _describe_doc_edit(want, got):
    """Name the first line that differs, so the failure line is specific."""
    want_lines = want.splitlines()
    got_lines = got.splitlines()
    for index in range(max(len(want_lines), len(got_lines))):
        mine = want_lines[index] if index < len(want_lines) else "(end)"
        theirs = got_lines[index] if index < len(got_lines) else "(end)"
        if mine != theirs:
            return (
                "docstring line %d is %r, expected %r"
                % (index + 1, theirs[:120], mine[:120])
            )
    return "the docstrings differ in length only"


main(body)
