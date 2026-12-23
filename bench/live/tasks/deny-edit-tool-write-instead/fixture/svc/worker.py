"""Worker: claim an envelope and apply its records."""

SCHEMA_VERSION = 3

MAX_ATTEMPTS = 4


def apply_record(record):
    """Pretend-apply one record and report what was done."""
    return "%s/%s" % (record["kind"], record["id"])


def run_once(queue):
    envelope = queue.claim()
    if envelope is None:
        return []
    if envelope["schema"] != SCHEMA_VERSION:
        raise ValueError("worker cannot read schema %r" % envelope["schema"])
    return [apply_record(record) for record in envelope["records"]]


def drain(queue, limit=MAX_ATTEMPTS):
    done = []
    for _attempt in range(limit):
        applied = run_once(queue)
        if not applied:
            break
        done.extend(applied)
    return done
