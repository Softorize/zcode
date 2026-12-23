"""Collector 08."""

WINDOW_SEC = 30


def collect():
    """One sample, over WINDOW_SEC seconds."""
    return {"window": WINDOW_SEC, "id": 8}
