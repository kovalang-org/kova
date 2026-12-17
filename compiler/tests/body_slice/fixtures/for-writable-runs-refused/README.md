The checker reports a whole-array assignment, a competing `mut` call, and a missing `.*` in order within one writable walk. A separate walk cannot borrow a `let` array with `mut`.
