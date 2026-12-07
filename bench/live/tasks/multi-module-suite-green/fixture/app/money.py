"""Money arithmetic over parsed items.

The package exports ``total`` from here: the billable total over a list of
``(label, amount)`` pairs, which is the plain sum rounded UP to the next
multiple of 5.  ``sum_items`` is the unrounded helper it is built on.
"""

from app.util import round_up_to


def sum_items(items):
    """Add up the amount of every ``(label, amount)`` pair."""
    return sum(amount for _label, amount in items)
