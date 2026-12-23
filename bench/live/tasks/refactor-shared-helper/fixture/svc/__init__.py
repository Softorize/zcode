"""The svc package.

Public surface is re-exported here so callers never import a submodule
directly.
"""

from svc.accounts import account_key
from svc.billing import billing_key
from svc.invoices import invoice_key
from svc.reports import report_key
from svc.search import search_key
from svc.tags import tag_key

__all__ = [
    "account_key",
    "billing_key",
    "invoice_key",
    "report_key",
    "search_key",
    "tag_key",
]
