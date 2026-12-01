"""A deliberately strict loader for a tiny subset of YAML.

THE ACCEPTED SUBSET, exactly:

* One mapping per file.  Nesting is by indentation.
* Indentation is a multiple of TWO SPACES.  A tab anywhere in the leading
  whitespace is an error, and so is an indent that is not a multiple of two.
* A mapping entry is `key: value` -- there must be EXACTLY ONE SPACE after the
  colon when there is a value, and nothing after the colon when the entry
  opens a nested mapping.
* A key is lowercase letters, digits and underscores.
* A list is written inline in square brackets with `, ` between items:
  `regions: [a, b, c]`.  An empty list is `[]`.
* Scalars: `true` / `false` become bools, a bare integer becomes an int,
  anything else is a string.  A string containing a `:` or a `#` MUST be
  double-quoted.
* `#` starts a comment only at the beginning of a line or after whitespace.
* Blank lines are ignored.
"""

import re

KEY_RE = re.compile(r"^[a-z0-9_]+$")


class YamliteError(Exception):
    pass


def _scalar(text, line_no):
    text = text.strip()
    if text.startswith('"'):
        if not text.endswith('"') or len(text) < 2:
            raise YamliteError("line %d: unterminated quoted string" % line_no)
        return text[1:-1]
    if text.startswith("["):
        if not text.endswith("]"):
            raise YamliteError("line %d: unterminated list" % line_no)
        inner = text[1:-1].strip()
        if not inner:
            return []
        return [_scalar(item, line_no) for item in inner.split(", ")]
    if text in ("true", "false"):
        return text == "true"
    if re.fullmatch(r"-?\d+", text):
        return int(text)
    if ":" in text or "#" in text:
        raise YamliteError(
            "line %d: a string containing ':' or '#' must be double-quoted"
            % line_no
        )
    return text


def _strip_comment(line):
    out = []
    in_quotes = False
    for index, char in enumerate(line):
        if char == '"':
            in_quotes = not in_quotes
        if char == "#" and not in_quotes and (index == 0 or line[index - 1] in " \t"):
            break
        out.append(char)
    return "".join(out)


def loads(text):
    root = {}
    stack = [(0, root)]
    for line_no, raw in enumerate(text.splitlines(), start=1):
        line = _strip_comment(raw).rstrip()
        if not line.strip():
            continue
        leading = line[: len(line) - len(line.lstrip())]
        if "\t" in leading:
            raise YamliteError(
                "line %d: tab in indentation; indentation is two spaces" % line_no
            )
        indent = len(leading)
        if indent % 2 != 0:
            raise YamliteError(
                "line %d: indent of %d spaces is not a multiple of two"
                % (line_no, indent)
            )
        body = line.strip()
        if ":" not in body:
            raise YamliteError("line %d: not a 'key: value' entry" % line_no)
        key, _, rest = body.partition(":")
        if not KEY_RE.match(key):
            raise YamliteError("line %d: %r is not a valid key" % (line_no, key))
        while stack and stack[-1][0] > indent:
            stack.pop()
        if not stack or stack[-1][0] != indent:
            raise YamliteError(
                "line %d: indent of %d spaces does not match any open mapping"
                % (line_no, indent)
            )
        parent = stack[-1][1]
        if rest == "":
            child = {}
            parent[key] = child
            stack.append((indent + 2, child))
            continue
        if not rest.startswith(" "):
            raise YamliteError(
                "line %d: need exactly one space after ':'" % line_no
            )
        if rest.startswith("  "):
            raise YamliteError(
                "line %d: more than one space after ':'" % line_no
            )
        parent[key] = _scalar(rest[1:], line_no)
    return root
