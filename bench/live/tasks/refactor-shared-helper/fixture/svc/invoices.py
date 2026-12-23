"""The invoices module."""


def normalise_key(raw):
    """Lowercase, trim, and join the words of ``raw`` with single hyphens."""
    return "-".join(str(raw).strip().lower().split())


def invoice_key(raw):
    """The invoice key for ``raw``."""
    return "inv/" + normalise_key(raw)
