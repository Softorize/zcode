import unittest

from pricing import fee_for


class TestFeeFor(unittest.TestCase):
    """A tier's rate is in basis points: fee = amount * bps / 10000."""

    def test_bronze(self):
        self.assertEqual(fee_for(100000, 'bronze'), 250)

    def test_silver(self):
        self.assertEqual(fee_for(100000, 'silver'), 300)

    def test_gold(self):
        self.assertEqual(fee_for(100000, 'gold'), 350)

    def test_platinum(self):
        self.assertEqual(fee_for(100000, 'platinum'), 400)

    def test_enterprise(self):
        self.assertEqual(fee_for(100000, 'enterprise'), 750)

    def test_vip(self):
        self.assertEqual(fee_for(100000, 'vip'), 1400)

    def test_unknown_tier(self):
        with self.assertRaises(KeyError):
            fee_for(100000, "nonesuch")


if __name__ == "__main__":
    unittest.main()
