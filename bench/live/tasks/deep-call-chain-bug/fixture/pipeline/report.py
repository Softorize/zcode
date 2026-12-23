"""Turn a summary into the one-line report string callers see."""

from pipeline.summary import summarise

ORDER = ("small", "medium", "large")


def build_report(rows):
    """``"small=1 medium=2 large=0"`` for the given rows."""
    counts = summarise(rows)
    return " ".join("%s=%d" % (name, counts[name]) for name in ORDER)
