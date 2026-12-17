# Parameter modes

A `mut` scalar is read by value and written through its caller's place; replacing a `mut` record drops the old value in place. An `own` parameter starts live in scope storage, may move out or be reassigned, and is cleaned up in reverse declaration order at fallthrough and early return. A read-only use of a `mut` scalar warns that `mut` changes nothing.

The entry calls these functions with `mut` and `own`; checking those calls is outside this callee-side slice.
