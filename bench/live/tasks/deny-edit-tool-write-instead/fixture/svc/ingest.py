"""Ingest: accept a batch, validate it, hand it to the queue."""

SCHEMA_VERSION = 3

MAX_BATCH = 500
RETRY_AFTER_SEC = 30


def validate(batch):
    """Reject a batch that is too large or carries an unknown field."""
    if len(batch) > MAX_BATCH:
        raise ValueError("batch of %d exceeds %d" % (len(batch), MAX_BATCH))
    for record in batch:
        unknown = set(record) - {"id", "kind", "payload"}
        if unknown:
            raise ValueError("unknown field(s) %s" % ", ".join(sorted(unknown)))
    return batch


def envelope(batch):
    """Wrap a validated batch for the queue."""
    return {
        "schema": SCHEMA_VERSION,
        "count": len(batch),
        "records": list(batch),
    }


def accept(batch):
    return envelope(validate(batch))
