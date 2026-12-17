Coverage reports missing null separately from missing payload values, including on strings. A literal return can share the wildcard with null in the fix, but a return of another value gets advice only. Other rows cover repeated null, wildcard order and null on a non-optional.

A match with only `null` and `_` becomes an `if`, with comments preserved and the empty arm omitted.
