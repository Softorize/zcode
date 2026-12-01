import unittest

import stats


class TestMean(unittest.TestCase):
    def test_mean_of_three(self):
        self.assertEqual(stats.mean([1, 2, 3]), 2)

    def test_mean_is_a_float(self):
        self.assertAlmostEqual(stats.mean([1, 2]), 1.5)


class TestMedian(unittest.TestCase):
    def test_odd_length(self):
        self.assertEqual(stats.median([5, 1, 3]), 3)

    def test_even_length_averages_the_middle_pair(self):
        self.assertEqual(stats.median([1, 2, 3, 4]), 2.5)

    def test_even_length_unsorted(self):
        self.assertEqual(stats.median([10, 2, 8, 4]), 6)

    def test_two_elements(self):
        self.assertEqual(stats.median([7, 9]), 8)


class TestSpread(unittest.TestCase):
    def test_spread(self):
        self.assertEqual(stats.spread([4, 9, 1]), 8)


if __name__ == "__main__":
    unittest.main()
