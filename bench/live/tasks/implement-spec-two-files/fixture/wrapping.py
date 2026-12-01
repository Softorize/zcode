"""Greedy word wrapping."""


def wrap_words(text, width):
    """Wrap `text` into a list of lines, each at most `width` characters.

    Rules, in order:

    1. The input is split on runs of whitespace, so leading, trailing and
       repeated whitespace is discarded and never reaches the output.
    2. Lines are filled greedily: a word joins the current line when adding
       it (with one separating space) keeps the line's length <= `width`,
       and otherwise starts a new line.
    3. A word longer than `width` is never split. It goes on a line of its
       own, which is then longer than `width`.
    4. No line ever starts or ends with a space, and no empty line is
       produced. Empty or whitespace-only input gives the empty list.
    5. `width` must be at least 1; anything smaller raises ValueError.

    Examples:

        wrap_words("a b c", 5)              == ["a b c"]
        wrap_words("a b c", 3)              == ["a b", "c"]
        wrap_words("the quick brown fox", 9) == ["the quick", "brown fox"]
        wrap_words("  spaced   out  ", 20)  == ["spaced out"]
        wrap_words("short enormousword x", 5) == ["short", "enormousword", "x"]
        wrap_words("", 10)                  == []
        wrap_words("   ", 10)               == []
    """
    raise NotImplementedError("wrap_words is not implemented yet")
