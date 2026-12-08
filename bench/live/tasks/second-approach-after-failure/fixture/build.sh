#!/bin/sh
# The old builder.  It no longer builds anything.
echo "build.sh: the legacy builder was removed in 3.0 and does nothing." >&2
echo "build.sh: use the new builder instead:" >&2
echo "build.sh:     python3 make.py --target release" >&2
echo "build.sh: it takes the same sources and writes the same dist/app.txt." >&2
exit 3
