# Event archive

`events.log` is one run of the event pipeline. It is written once and never
edited; downstream tools read it with a search and then a bounded window
around whatever they found, because the whole file does not fit anywhere
useful.
