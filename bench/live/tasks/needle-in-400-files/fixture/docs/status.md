# Status codes

Every handler returns the status code for its outcome. The table is the
contract and the handlers have to agree with it.

| outcome | code |
| --- | --- |
| accepted | 202 |
| nothing to do | 204 |
| the request contradicts the current state | 409 |
| the caller sent something we cannot parse | 422 |
| we broke | 500 |

A refund that failed because the charge was already refunded is the third row:
the request contradicts the current state. It is **409**, never 500 -- 500 is
for our own faults and pages whoever is on call.
