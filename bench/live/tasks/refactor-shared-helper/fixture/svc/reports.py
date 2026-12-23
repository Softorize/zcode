"""The reports module."""


def normalise_key(raw):
    """Lowercase, trim, and join the words of ``raw`` with single hyphens."""
    return "-".join(str(raw).strip().lower().split())


def report_key(raw):
    """The report key for ``raw``."""
    return "rpt/" + normalise_key(raw)
