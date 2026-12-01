import unittest

import report
import userstore
from userstore.backend import fetch_user_data


class TestBackend(unittest.TestCase):
    def test_known_user(self):
        self.assertEqual(fetch_user_data(1)["name"], "ada")

    def test_unknown_user(self):
        self.assertIsNone(fetch_user_data(99))

    def test_exported_from_package(self):
        self.assertIs(userstore.fetch_user_data, fetch_user_data)


class TestCache(unittest.TestCase):
    def test_caches(self):
        store = userstore.CachedStore()
        store.get(1)
        store.get(1)
        self.assertEqual(store.hits(), 1)


class TestReport(unittest.TestCase):
    def test_active_names(self):
        self.assertEqual(report.active_names(), ["ada"])

    def test_describe(self):
        self.assertEqual(report.describe(2), "grace (inactive)")
        self.assertEqual(report.describe(99), "unknown user 99")


if __name__ == "__main__":
    unittest.main()
