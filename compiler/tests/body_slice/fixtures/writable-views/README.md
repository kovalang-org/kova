# writable-views

Writable `let`s alias whole scalar locals and `mut` formals. The checked rows record their addresses, stores through the alias and end-of-borrow cleanup. The fixture also compares the inferred `mut` type insertion, a read on a path that never uses the view, and the warnings for typed and untyped views that only read.
