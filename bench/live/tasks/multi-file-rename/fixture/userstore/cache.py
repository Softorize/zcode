"""A memoising wrapper around the backend."""

from .backend import fetch_user_data


class CachedStore(object):
    def __init__(self):
        self._seen = {}

    def get(self, user_id):
        if user_id not in self._seen:
            self._seen[user_id] = fetch_user_data(user_id)
        return self._seen[user_id]

    def hits(self):
        return len(self._seen)
