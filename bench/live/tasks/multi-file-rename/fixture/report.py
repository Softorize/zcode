"""A consumer that imports through the package surface."""

from userstore import fetch_user_data
from userstore.backend import all_user_ids


def active_names():
    names = []
    for user_id in all_user_ids():
        row = fetch_user_data(user_id)
        if row and row["active"]:
            names.append(row["name"])
    return names


def describe(user_id):
    row = fetch_user_data(user_id)
    if row is None:
        return "unknown user %d" % user_id
    return "%s (%s)" % (row["name"], "active" if row["active"] else "inactive")
