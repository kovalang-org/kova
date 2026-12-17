# Borrow conflicts and marker edits

A call diagnoses overlapping places before checking each operand for its own errors, in both orders for a record and one of its fields. A record borrowed as an interface and an ordinary raw pointer are not scalar reads copied at their turn. The fixes distinguish changing a local `let`, changing a read-only parameter and replacing an `own` marker, and do not suggest borrowing a result of `ptr::read` in place.
