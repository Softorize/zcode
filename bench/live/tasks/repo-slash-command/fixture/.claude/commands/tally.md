---
description: Total a name,amount CSV into tally.txt
---

Total up the CSV file named by $ARGUMENTS.

The file has a header line `name,amount` and then one record per line, two
fields each. Amounts are integers and a name may appear many times.

Write `tally.txt` in the repository root, and nothing else:

- one line `name=total` for each distinct name, sorted by name ascending,
  where total is the sum of that name's amounts written as a plain integer
- then one final line `total=N`, N being the sum of every amount in the file

Every line ends with a newline. Do not write anything else into the file --
no header, no blank line, no commentary.
