"""The bucket boundaries.

The sizing rule, from docs/buckets.md:

    small    value < 10
    medium   10 <= value < 100
    large    value >= 100
"""


def bucket_for(value):
    """The bucket ``value`` belongs to."""
    if value <= 10:
        return "small"
    if value < 100:
        return "medium"
    return "large"
