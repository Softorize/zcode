"""Work out what a shipment costs."""

BASE_PER_KG = 7
ZONE_SURCHARGE = {"dom": 0, "eu": 12, "intl": 40}
BULK_DISCOUNT_PER_KG = 9


def rate_for(weight_kg, zone):
    """The rate, in whole currency units, for ``weight_kg`` into ``zone``."""
    base = BASE_PER_KG * weight_kg
    surcharge = ZONE_SURCHARGE.get(zone, 0)
    discount = BULK_DISCOUNT_PER_KG * max(0, weight_kg - 1)
    return base + surcharge - discount
