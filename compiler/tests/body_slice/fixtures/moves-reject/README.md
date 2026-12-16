# moves-reject

One move or `own` error per body: a use after a move on the same path, after a join, and after an `own`-less take (whose fix the use rewrites); `own` missing, and `own` before a `return`'s value, plain data and a new value; a second move of a local given a new value; and a move in a block with another error, whose use after the `if` is still reported. A body that leaves the slice after a move inside an `if` is followed by one whose check must start from a clean state: the move it reports is its own.
