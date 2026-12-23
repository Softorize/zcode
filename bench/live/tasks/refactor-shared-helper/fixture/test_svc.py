"""The public surface of svc.  Do not edit: this is the contract."""

import unittest

import svc


class KeyTests(unittest.TestCase):
    def test_account(self):
        self.assertEqual(svc.account_key("  Ada  Lovelace "), "acct/ada-lovelace")

    def test_billing(self):
        self.assertEqual(svc.billing_key("Grace HOPPER"), "bill/grace-hopper")

    def test_invoice(self):
        self.assertEqual(svc.invoice_key("Alan\tTuring"), "inv/alan-turing")

    def test_report(self):
        self.assertEqual(svc.report_key("Q3   Summary"), "rpt/q3-summary")

    def test_search(self):
        self.assertEqual(svc.search_key(" OPEN tickets "), "q/open-tickets")

    def test_tag(self):
        self.assertEqual(svc.tag_key("Needs Review"), "tag/needs-review")

    def test_empty(self):
        self.assertEqual(svc.tag_key("   "), "tag/")


if __name__ == "__main__":
    unittest.main()
