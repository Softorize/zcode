import unittest

from app.money import total


class TotalTest(unittest.TestCase):
    def test_rounds_the_sum_up_to_the_next_five(self):
        self.assertEqual(total([("a", 11), ("b", 13)]), 25)

    def test_an_exact_multiple_is_unchanged(self):
        self.assertEqual(total([("a", 20)]), 20)

    def test_no_items_is_zero(self):
        self.assertEqual(total([]), 0)


if __name__ == "__main__":
    unittest.main()
