# typed-locals

Untyped `let` and `var` locals whose values don't show their types: an operator's result, a call's, a constant's, a copy of a record parameter and a `!`; beside them, values that show theirs (a conversion, `true`, a struct literal). A literal given its type, as `u8(3)`, isn't among them: the formatter writes it `let b: u8 = 3` before the check. The existing compiler writes each missing type after the name and checks the file again, so the recording has a second check of the rewritten source, and the receipt compares the types the port would write with those insertions; the checked image and graphs belong to that second check. The one in `main`, which the slice skips, is skipped with its reason.

Left out of the slice: an untyped local in a file that declares a type alias (the type may be written by the alias), one whose value starts with a type name the slice doesn't resolve (another module's, C's, one with type arguments), and an untyped `&mut`.
