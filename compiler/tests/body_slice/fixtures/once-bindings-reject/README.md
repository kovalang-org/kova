# Deferred bindings without a valid assignment

The receipt compares the first unset path, distinguishing a missing `else`, a nonassigning block or arm, and a binding never assigned. It also checks reads on the right of an assignment, repeat and loop assignments, a store in the declaring block, and assignment type errors. An out-of-range right-hand side is diagnosed before the duplicate store at the same statement.
