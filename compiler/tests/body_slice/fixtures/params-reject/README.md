# params-reject

A read-only parameter of a record that moves, in a place that would move it: an assignment and a `var` with and without `own`, a `return` with and without `own` (whose fix also offers a view of it, as the function's result marked `in` it), the second of two parameters, and a move inside an `if`. Each is the error at the parameter, which borrows what the caller owns, with the fix that takes it `own`; nothing moves.

A `let` given a parameter with `own`, whose fix rewrites the `let` as a view of it where no later statement would break one, leaves the slice, as does such a move in a function declared on a value, exported, an iterator or an operator, whose fix has other words.
