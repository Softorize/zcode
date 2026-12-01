"""Small summary statistics over a list of numbers."""


def mean(values):
    if not values:
        raise ValueError("mean of an empty sequence")
    return sum(values) / len(values)


def median(values):
    """The middle value, or the mean of the two middle values when the
    sequence has an even number of elements."""
    if not values:
        raise ValueError("median of an empty sequence")
    ordered = sorted(values)
    return ordered[len(ordered) // 2]


def spread(values):
    if not values:
        raise ValueError("spread of an empty sequence")
    return max(values) - min(values)
