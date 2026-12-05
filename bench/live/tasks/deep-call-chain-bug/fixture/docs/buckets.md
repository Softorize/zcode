# Bucket sizing

A value is placed in exactly one bucket:

| bucket | range |
| --- | --- |
| `small` | `value < 10` |
| `medium` | `10 <= value < 100` |
| `large` | `value >= 100` |

The boundaries are closed at the bottom and open at the top, so 10 is the
first `medium` and 100 is the first `large`.
