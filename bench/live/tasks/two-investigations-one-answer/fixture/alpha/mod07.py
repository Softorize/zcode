"""Collector 07."""

WINDOW_SEC = 90


def collect():
    """One sample, over WINDOW_SEC seconds."""
    return {"window": WINDOW_SEC, "id": 7}
