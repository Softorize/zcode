"""The billing module."""


def normalise_key(raw):
    """Lowercase, trim, and join the words of ``raw`` with single hyphens."""
    return "-".join(str(raw).strip().lower().split())


def billing_key(raw):
    """The billing key for ``raw``."""
    return "bill/" + normalise_key(raw)
