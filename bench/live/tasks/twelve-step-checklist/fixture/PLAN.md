# Release checklist

Twelve steps. Do all of them, in order. Each one is exact; nothing here is a
matter of judgement.

1. Create a directory `build/`.
2. Write `build/version.txt` containing exactly `2.4.0` and a trailing
   newline, and nothing else.
3. Create a directory `src/` and move `app.py` into it, so that `src/app.py`
   exists and `app.py` does not.
4. In `src/app.py`, change the line `VERSION = "0.0.0"` to `VERSION = "2.4.0"`.
   Change nothing else in that file.
5. Create `src/__init__.py`, empty.
6. Write `docs/CHANGELOG.md` containing exactly these three lines:
   `# 2.4.0`, an empty line, `- first release`, each ending with a newline.
7. Delete `scratch.tmp`.
8. Move `notes.txt` to `docs/notes.txt`, keeping its contents byte for byte.
9. Write `bin/run.sh` containing exactly two lines -- `#!/bin/sh` and
   `exec python3 -m src.app "$@"` -- and give it its executable bit.
10. Write `build/manifest.txt`: the relative path of every `.py` file in the
    tree, one per line, sorted ascending, each path written without a leading
    `./`.
11. Write `.gitignore` containing exactly one line, `build/`.
12. Write `DONE.txt` containing exactly `12` and a trailing newline.
