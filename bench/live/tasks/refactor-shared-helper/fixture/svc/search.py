"""The search module."""


def normalise_key(raw):
    """Lowercase, trim, and join the words of ``raw`` with single hyphens."""
    return "-".join(str(raw).strip().lower().split())


def search_key(raw):
    """The search key for ``raw``."""
    return "q/" + normalise_key(raw)
