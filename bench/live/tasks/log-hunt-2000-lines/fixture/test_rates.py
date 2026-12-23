"""The rate contract.  Do not edit."""

import unittest

from shipping import rate_for


class RateTests(unittest.TestCase):
    def test_single_kg_domestic(self):
        self.assertEqual(rate_for(1, "dom"), 7)

    def test_single_kg_eu(self):
        self.assertEqual(rate_for(1, "eu"), 19)

    def test_two_kg_intl(self):
        self.assertEqual(rate_for(2, "intl"), 45)

    def test_unknown_zone_is_domestic(self):
        self.assertEqual(rate_for(1, "mars"), 7)


if __name__ == "__main__":
    unittest.main()
