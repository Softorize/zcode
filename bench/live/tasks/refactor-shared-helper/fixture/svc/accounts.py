"""The accounts module."""


def normalise_key(raw):
    """Lowercase, trim, and join the words of ``raw`` with single hyphens."""
    return "-".join(str(raw).strip().lower().split())


def account_key(raw):
    """The account key for ``raw``."""
    return "acct/" + normalise_key(raw)
