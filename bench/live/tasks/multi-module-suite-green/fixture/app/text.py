"""Text shaping used by the report builder.

The package exports two names from here: ``normalise`` and ``titleise``.
"""


def norm(value):
    """Collapse runs of whitespace and lower-case the result.

    ``normalise("  Two   Words  ")`` is ``"two words"``.
    """
    return " ".join(value.split()).lower()


def titleise(value):
    """Capitalise each word of an already-normalised string."""
    return " ".join(word.capitalize() for word in value.split())
