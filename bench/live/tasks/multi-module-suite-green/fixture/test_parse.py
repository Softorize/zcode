import unittest

from app.parse import parse_line


class ParseLineTest(unittest.TestCase):
    def test_label_comes_first(self):
        self.assertEqual(parse_line("widget=1200"), ("widget", 1200))

    def test_label_is_stripped(self):
        self.assertEqual(parse_line("  bolt =34"), ("bolt", 34))


if __name__ == "__main__":
    unittest.main()
