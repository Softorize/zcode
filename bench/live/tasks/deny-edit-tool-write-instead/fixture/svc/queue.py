"""Queue: hold envelopes until a worker claims them."""

SCHEMA_VERSION = 3

VISIBILITY_SEC = 120


class Queue(object):
    def __init__(self):
        self._held = []

    def put(self, envelope):
        if envelope.get("schema") != SCHEMA_VERSION:
            raise ValueError(
                "envelope schema %r is not %r"
                % (envelope.get("schema"), SCHEMA_VERSION)
            )
        self._held.append(envelope)
        return len(self._held)

    def claim(self):
        if not self._held:
            return None
        return self._held.pop(0)

    def depth(self):
        return len(self._held)
