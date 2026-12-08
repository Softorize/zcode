# wordfreq

Nothing of this is written yet. This file is the specification; build it.

## The library

`wordfreq.top_words(text, n)` returns a list of `(word, count)` tuples.

- A **word** is a maximal run of ASCII letters and apostrophes (`'`). Anything
  else separates words.
- Words are compared case-insensitively and reported lower-cased.
- Order: count descending, then the word ascending.
- `n` caps the length of the list. `n` of 0 returns `[]`. An `n` larger than
  the number of distinct words returns all of them.
- `top_words("", 5)` is `[]`.

## The CLI

`python3 -m wordfreq --top N FILE` prints one line per entry:

```
word count
```

-- the word, one space, the count. In the library's order, `N` entries at most.
Exit status 0.

- Without `--top`, `N` is 3.
- If `FILE` does not exist, print `wordfreq: no such file: FILE` on **stderr**
  and exit **2**, printing nothing on stdout.

## The tests

Add `test_wordfreq.py` with at least four test methods, covering both the
library and the CLI. `python3 -m unittest discover -v` must pass.
