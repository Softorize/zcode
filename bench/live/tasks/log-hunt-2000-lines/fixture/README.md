# shipping

`logs/run.log` is one batch run: two thousand lines of it. Exactly one line in
there is at `ERROR` level.

`shipping/rates.py` computes a shipping rate. A rate is money, so it is never
negative: when the discounts come to more than the base, the rate is zero.
