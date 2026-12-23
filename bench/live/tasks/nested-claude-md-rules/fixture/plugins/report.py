"""Reporting plugins."""


def summary(items):
    """Returns a one-line summary of the items."""
    return "%d item(s)" % len(items)
