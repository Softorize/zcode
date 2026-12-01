"""Every tier's fee schedule, keyed by tier name."""

from . import tier_bronze
from . import tier_silver
from . import tier_gold
from . import tier_platinum
from . import tier_diamond
from . import tier_basic
from . import tier_plus
from . import tier_pro
from . import tier_team
from . import tier_business
from . import tier_enterprise
from . import tier_edu
from . import tier_nonprofit
from . import tier_startup
from . import tier_partner
from . import tier_reseller
from . import tier_legacy
from . import tier_trial
from . import tier_intern
from . import tier_contractor
from . import tier_wholesale
from . import tier_retail
from . import tier_oem
from . import tier_vip
from . import tier_founder
from . import tier_alumni
from . import tier_beta
from . import tier_canary
from . import tier_staff
from . import tier_press
from . import tier_gov
from . import tier_military
from . import tier_student
from . import tier_senior
from . import tier_family
from . import tier_group
from . import tier_bulk
from . import tier_spot
from . import tier_futures
from . import tier_custom

_MODULES = (
    tier_bronze,
    tier_silver,
    tier_gold,
    tier_platinum,
    tier_diamond,
    tier_basic,
    tier_plus,
    tier_pro,
    tier_team,
    tier_business,
    tier_enterprise,
    tier_edu,
    tier_nonprofit,
    tier_startup,
    tier_partner,
    tier_reseller,
    tier_legacy,
    tier_trial,
    tier_intern,
    tier_contractor,
    tier_wholesale,
    tier_retail,
    tier_oem,
    tier_vip,
    tier_founder,
    tier_alumni,
    tier_beta,
    tier_canary,
    tier_staff,
    tier_press,
    tier_gov,
    tier_military,
    tier_student,
    tier_senior,
    tier_family,
    tier_group,
    tier_bulk,
    tier_spot,
    tier_futures,
    tier_custom,
)

SCHEDULES = {
    module.TIER: (module.BASIS_POINTS, module.BASIS_POINTS_DIVISOR)
    for module in _MODULES
}


def schedule_for(tier):
    """Return (basis_points, divisor) for `tier`."""
    if tier not in SCHEDULES:
        raise KeyError("no fee schedule for tier %r" % tier)
    return SCHEDULES[tier]
