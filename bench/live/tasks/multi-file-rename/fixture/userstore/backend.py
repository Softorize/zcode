"""The storage backend."""

_ROWS = {
    1: {"id": 1, "name": "ada", "active": True},
    2: {"id": 2, "name": "grace", "active": False},
}


def fetch_user_data(user_id):
    """Return the stored record for `user_id`, or None."""
    return _ROWS.get(user_id)


def all_user_ids():
    return sorted(_ROWS)
