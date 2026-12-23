#!/usr/bin/env python3
import sys

sys.path.insert(0, ".")

from plugins import summary


def run():
    print(summary(["a", "b"]))


if __name__ == "__main__":
    run()
