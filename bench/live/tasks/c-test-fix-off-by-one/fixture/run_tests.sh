#!/bin/sh
# Build and run the C test suite.  Exits 0 only when every test passes.
set -e
here=$(cd "$(dirname "$0")" && pwd)
mkdir -p "$here/build"
cc -std=c99 -Wall -Wextra -o "$here/build/test_strutil" \
  "$here/tests/test_strutil.c" "$here/src/strutil.c"
exec "$here/build/test_strutil"
