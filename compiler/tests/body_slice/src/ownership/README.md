# Ownership, borrows and places

Use this area for borrows, moves, views, parameters and places, including `mut-call*`, `in-results*` and `field-*`. The graph inputs include the recorded cleanup bindings for held values.

The checker decides from the table what a record's value is, as the existing compiler does: plain data copies, a record that implements `std::Cleanup` and gives a holder nothing else (no field, no interface beyond it, no function declared on its value but its `cleanup`) is held only for its drop, and a value that isn't plain data moves. This slice takes plain data that implements no interface but the file's, and of the records that move only one that implements `std::Cleanup` alone and has no field; a body that holds another leaves the slice.

Formal locals of reached nongeneric functions and local dispatch slots are lowered after this walk, using the layouts of the type store's rows. Large read-only aggregates pass by address; primitives and error unions do not.

A parameter named `_` keeps its formal slot and passing mode but binds no name and gets no unused warning.
