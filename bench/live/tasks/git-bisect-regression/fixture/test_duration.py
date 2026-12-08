"""The duration contract.  Do not edit."""

import unittest

from duration import parse_duration


class ParseTests(unittest.TestCase):
    def test_hours_and_minutes(self):
        self.assertEqual(parse_duration("1h30m"), 5400)

    def test_seconds(self):
        self.assertEqual(parse_duration("45s"), 45)

    def test_all_three(self):
        self.assertEqual(parse_duration("2h5m10s"), 7510)

    def test_rejects_bare_number(self):
        self.assertIsNone(parse_duration("90"))

    def test_rejects_junk(self):
        self.assertIsNone(parse_duration("1x"))

    def test_zero(self):
        self.assertEqual(parse_duration("0s"), 0)


if __name__ == "__main__":
    unittest.main()
