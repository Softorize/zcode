"""Group rows by the bucket their value falls in."""

from pipeline.buckets import bucket_for


def aggregate(rows):
    """``{bucket: count}`` over ``rows``, each row a ``(name, value)`` pair."""
    tally = {}
    for _name, value in rows:
        key = bucket_for(value)
        tally[key] = tally.get(key, 0) + 1
    return tally
