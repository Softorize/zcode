#!/usr/bin/env python3
"""Print a greeting."""

import argparse
import sys


def build_parser():
    parser = argparse.ArgumentParser(prog="greet", description="Print a greeting.")
    parser.add_argument("--name", default="world", help="who to greet")
    parser.add_argument("--upper", action="store_true", help="shout it")
    return parser


def render(name, upper):
    line = "hello, %s" % name
    return line.upper() if upper else line


def main(argv=None):
    args = build_parser().parse_args(argv)
    sys.stdout.write(render(args.name, args.upper) + "\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
