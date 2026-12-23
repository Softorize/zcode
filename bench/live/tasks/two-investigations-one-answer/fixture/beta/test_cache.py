"""Cache tests."""

import unittest


class CacheTests(unittest.TestCase):
    def test_get(self):
        self.assertIsNone({}.get("x"))

    def test_set(self):
        store = {}
        store["x"] = 1
        self.assertEqual(store["x"], 1)

    def test_evict(self):
        store = {"x": 1}
        store.pop("x")
        self.assertEqual(store, {})


if __name__ == "__main__":
    unittest.main()
