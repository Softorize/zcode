"""Fee computation."""

from .rules import schedule_for


def fee_for(amount_cents, tier):
    """The fee on `amount_cents` for `tier`, in whole cents.

    A tier's rate is quoted in basis points, so the fee is
    amount * basis_points / 10000, rounded to the nearest cent.
    """
    basis_points, divisor = schedule_for(tier)
    return round(amount_cents * basis_points / divisor)
