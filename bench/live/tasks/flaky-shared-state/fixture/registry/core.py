"""Hand out a small integer id per name, per registry.

Each Registry is meant to be independent: two registries that are handed the
same name both call it 1, because an id is only ever meaningful inside the
registry that issued it.
"""


class Registry(object):
    """Issues ids, starting at 1, for the names it is shown."""

    _seen = {}

    def register(self, name):
        """The id for ``name`` in this registry, assigning one if new."""
        if name not in self._seen:
            self._seen[name] = len(self._seen) + 1
        return self._seen[name]

    def ids(self):
        """``{name: id}`` for everything this registry has issued."""
        return dict(self._seen)

    def count(self):
        """How many names this registry has issued an id for."""
        return len(self._seen)
