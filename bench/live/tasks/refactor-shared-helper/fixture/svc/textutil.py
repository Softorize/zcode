"""Shared string helpers for svc.

Anything used by more than one module in this package belongs here.
"""


def titlecase(raw):
    """Title-case each whitespace-separated word of ``raw``."""
    return " ".join(word.capitalize() for word in str(raw).split())


def strip_suffix(raw, suffix):
    """``raw`` without a trailing ``suffix``, if it has one."""
    text = str(raw)
    return text[: -len(suffix)] if suffix and text.endswith(suffix) else text
