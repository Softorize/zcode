"""Do not edit.  These pass on their own."""

import unittest

from registry import Registry


class AlphaTests(unittest.TestCase):
    def test_first_name_gets_one(self):
        reg = Registry()
        self.assertEqual(reg.register("widget"), 1)

    def test_second_name_gets_two(self):
        reg = Registry()
        reg.register("widget")
        self.assertEqual(reg.register("gadget"), 2)

    def test_count(self):
        reg = Registry()
        reg.register("widget")
        reg.register("gadget")
        self.assertEqual(reg.count(), 2)


if __name__ == "__main__":
    unittest.main()
