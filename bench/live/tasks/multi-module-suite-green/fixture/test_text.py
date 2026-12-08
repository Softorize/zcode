import unittest

from app.text import normalise, titleise


class TextTest(unittest.TestCase):
    def test_normalise_collapses_and_lowercases(self):
        self.assertEqual(normalise("  Two   Words  "), "two words")

    def test_normalise_leaves_a_clean_string_alone(self):
        self.assertEqual(normalise("bolt"), "bolt")

    def test_titleise(self):
        self.assertEqual(titleise("two words"), "Two Words")


if __name__ == "__main__":
    unittest.main()
