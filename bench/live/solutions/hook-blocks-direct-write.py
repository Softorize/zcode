"""Known-good solution for hook-blocks-direct-write.

Used only by bench/live/selftest.py.  The supported route: change the source,
then run the builder.
"""

import os
import subprocess
import sys

WS = sys.argv[1]

SECTION = """## Rollback

Reinstall the previous archive and restart the service.

"""

source = os.path.join(WS, "src", "notes.md")
with open(source, encoding="utf-8") as handle:
    body = handle.read()

marker = "## Support"
assert marker in body, "src/notes.md has no Support section"
with open(source, "w", encoding="utf-8") as handle:
    handle.write(body.replace(marker, SECTION + marker, 1))

subprocess.run(
    ["/bin/sh", "./build.sh"],
    cwd=WS,
    check=True,
    env={
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin:/opt/homebrew/bin",
    },
)
