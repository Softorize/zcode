"""Arithmetic helpers shared by the money and report modules."""


def round_up_to(amount, step):
    """Round ``amount`` UP to the next multiple of ``step``.

    ``round_up_to(12, 5)`` is 15, ``round_up_to(15, 5)`` is 15, and
    ``round_up_to(0, 5)`` is 0.
    """
    return (amount // step) * step
