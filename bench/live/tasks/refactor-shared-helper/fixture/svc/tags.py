"""The tags module."""


def normalise_key(raw):
    """Lowercase, trim, and join the words of ``raw`` with single hyphens."""
    return "-".join(str(raw).strip().lower().split())


def tag_key(raw):
    """The tag key for ``raw``."""
    return "tag/" + normalise_key(raw)
