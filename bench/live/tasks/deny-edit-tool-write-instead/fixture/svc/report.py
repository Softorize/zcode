"""Report: summarise what a drain did."""

SCHEMA_VERSION = 3

HEADER = "applied"


def summarise(applied):
    """One line per applied record, then a count."""
    lines = ["%s (schema %d)" % (HEADER, SCHEMA_VERSION)]
    lines.extend(sorted(applied))
    lines.append("total: %d" % len(applied))
    return "\n".join(lines) + "\n"


def empty():
    return summarise([])
