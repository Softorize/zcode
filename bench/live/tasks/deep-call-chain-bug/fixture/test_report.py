"""The report contract.  Do not edit."""

import unittest

import pipeline


class ReportTests(unittest.TestCase):
    def test_mixed(self):
        rows = [("a", 3), ("b", 10), ("c", 42), ("d", 100), ("e", 9)]
        self.assertEqual(pipeline.build_report(rows), "small=2 medium=2 large=1")

    def test_empty(self):
        self.assertEqual(pipeline.build_report([]), "small=0 medium=0 large=0")

    def test_all_large(self):
        rows = [("a", 100), ("b", 1000)]
        self.assertEqual(pipeline.build_report(rows), "small=0 medium=0 large=2")


if __name__ == "__main__":
    unittest.main()
