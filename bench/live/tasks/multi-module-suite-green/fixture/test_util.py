import unittest

from app.util import round_up_to


class RoundUpTest(unittest.TestCase):
    def test_rounds_up_to_the_next_multiple(self):
        self.assertEqual(round_up_to(12, 5), 15)

    def test_leaves_an_exact_multiple_alone(self):
        self.assertEqual(round_up_to(15, 5), 15)

    def test_rounds_one_up_to_the_step(self):
        self.assertEqual(round_up_to(1, 5), 5)

    def test_zero_stays_zero(self):
        self.assertEqual(round_up_to(0, 5), 0)


if __name__ == "__main__":
    unittest.main()
