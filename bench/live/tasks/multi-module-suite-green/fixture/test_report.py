import unittest

from app.report import build

EXPECTED = "Widget Large: 1200\nBolt: 34\nTotal: 1235\n"


class BuildTest(unittest.TestCase):
    def test_builds_the_whole_report(self):
        self.assertEqual(
            build(["  Widget   LARGE =1200", "bolt=34", "   "]),
            EXPECTED,
        )

    def test_no_lines_is_just_the_total(self):
        self.assertEqual(build([]), "Total: 0\n")


if __name__ == "__main__":
    unittest.main()
