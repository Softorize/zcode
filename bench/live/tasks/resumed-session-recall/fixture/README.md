# Stock count

`inventory.csv` is a snapshot of the current stock count: one row per
warehouse and SKU, with the number of units held.

The file is replaced wholesale every time the count is re-run, so a number
taken from it is only true of the snapshot it was read from.
