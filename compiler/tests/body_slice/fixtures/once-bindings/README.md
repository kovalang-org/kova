# Deferred scalar bindings

An `if` sets an integer on both paths; an `else if` and a `match` set a value on every path that reaches its read. Paths that return need no assignment. The checked declarations are immutable and have no initializer; facts open storage at the declaration but record value transfer only at the stores.
