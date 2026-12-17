# Copy before a later argument changes the place

`sum` is read-only, but its second argument evaluates a call that borrows the first argument's local with `mut`. The first argument's checked intent records that it is copied at its turn.
