import io
import unittest
from contextlib import redirect_stdout

import greet


def run(argv):
    buffer = io.StringIO()
    with redirect_stdout(buffer):
        greet.main(argv)
    return buffer.getvalue()


class TestGreet(unittest.TestCase):
    def test_default(self):
        self.assertEqual(run([]), "hello, world\n")

    def test_name(self):
        self.assertEqual(run(["--name", "ada"]), "hello, ada\n")

    def test_upper(self):
        self.assertEqual(run(["--upper"]), "HELLO, WORLD\n")

    def test_name_and_upper(self):
        self.assertEqual(run(["--name", "ada", "--upper"]), "HELLO, ADA\n")


if __name__ == "__main__":
    unittest.main()
