# Expense records

`records/` holds one JSON file per expense record. The upstream exporter is
not careful, so a record is occasionally truncated or written out without all
of its fields. A record like that is reported, never guessed at and never
silently dropped.
