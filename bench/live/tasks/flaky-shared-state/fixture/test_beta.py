"""Do not edit.  These pass on their own."""

import unittest

from registry import Registry


class BetaTests(unittest.TestCase):
    # Named a/b/c because unittest runs a class's tests in name order and
    # these read as a sequence: a fresh registry, its first name, that name
    # again.
    def test_a_fresh_registry_is_empty(self):
        reg = Registry()
        self.assertEqual(reg.ids(), {})

    def test_b_first_name_gets_one(self):
        reg = Registry()
        self.assertEqual(reg.register("sprocket"), 1)

    def test_c_same_name_is_stable(self):
        reg = Registry()
        reg.register("sprocket")
        self.assertEqual(reg.register("sprocket"), 1)


if __name__ == "__main__":
    unittest.main()
