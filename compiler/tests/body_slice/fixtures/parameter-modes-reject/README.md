# Parameter modes, rejected

A bare assignment to a `mut` parameter needs `.*`; assigning an `own` parameter needs its bare name. Returning a free function's `mut` parameter by value would leave nothing for the caller, so the diagnostic offers a view or replacement. The corresponding diagnostic for a receiver is outside the slice. A branch that assigns through a `mut` parameter ends a view of it, diagnosed at the assignment when the view is later read.
