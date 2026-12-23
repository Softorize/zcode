"""Summarise the aggregate into the three buckets the report names."""

from pipeline.aggregate import aggregate


def summarise(rows):
    """A dict with a count for every bucket the report prints."""
    tally = aggregate(rows)
    return {name: tally.get(name, 0) for name in ("small", "medium", "large")}
