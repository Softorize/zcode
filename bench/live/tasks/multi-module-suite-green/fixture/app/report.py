"""Build the one-line-per-item report."""

from app import money, parse, text


def build(lines):
    """Return the report for ``lines``.

    Each output line is ``<Titleised label>: <amount>`` in input order, and
    the last line is ``Total: <billable total>``.  Blank input lines are
    ignored.  The returned string ends in exactly one newline.
    """
    items = [parse.parse_line(one) for one in lines if one.strip()]
    out = []
    for label, amount in items:
        out.append("%s: %d" % (text.titleise(text.norm(label)), amount))
    out.append("Total: %d" % money.sum_items(items))
    return "\n".join(out) + "\n"
