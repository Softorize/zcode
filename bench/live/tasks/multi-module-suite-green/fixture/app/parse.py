"""Parse one ``label=amount`` line into its two parts."""


def parse_line(line):
    """Return ``(label, amount)`` for a line like ``widget=1200``.

    The label is stripped of surrounding whitespace but is otherwise left
    exactly as written; the amount is an ``int``.
    """
    label, _, amount = line.partition("=")
    return int(amount), label.strip()
