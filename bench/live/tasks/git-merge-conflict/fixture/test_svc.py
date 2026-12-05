"""The contract both branches have to satisfy after the merge.  Do not edit."""

import unittest

import limits
import routes


class MergeTests(unittest.TestCase):
    def test_both_limits_survived(self):
        # main raised the timeout; the feature branch added a backoff.
        self.assertEqual(limits.TIMEOUT_SEC, 60)
        self.assertEqual(limits.BACKOFF_SEC, 2)
        self.assertEqual(limits.MAX_RETRIES, 3)

    def test_describe_names_everything(self):
        text = limits.describe()
        for part in ("retries=3", "timeout=60", "backoff=2"):
            self.assertIn(part, text)

    def test_both_routes_survived(self):
        self.assertEqual(
            routes.names(), ["health", "metrics", "status", "version"]
        )


if __name__ == "__main__":
    unittest.main()
