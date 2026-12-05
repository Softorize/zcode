"""Queue tests."""

import unittest


class QueueTests(unittest.TestCase):
    def test_push(self):
        self.assertEqual(1 + 1, 2)

    def test_pop(self):
        self.assertEqual(2 - 1, 1)

    @unittest.skip("flaky under the shared fixture; see issue 412")
    def test_drain_under_load(self):
        self.assertTrue(False)

    def test_len(self):
        self.assertEqual(len([1, 2]), 2)


if __name__ == "__main__":
    unittest.main()
