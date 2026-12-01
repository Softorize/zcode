# userstore API

## `fetch_user_data(user_id)`

Return the stored record for `user_id`, or `None` when there is no such user.
Re-exported from the package root, so both of these work:

```python
from userstore import fetch_user_data
from userstore.backend import fetch_user_data
```

## `CachedStore`

Memoises `fetch_user_data` per user id. `hits()` reports how many distinct ids
have been looked up.
