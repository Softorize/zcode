# settings

`settings.py` holds one `NAME = value` per line.

`./sync.sh` pulls upstream's settings into `settings.py`. It rewrites the whole
file, in its own order, adding anything upstream has that you do not. It
refuses to run until `TIMEOUT` is present.
