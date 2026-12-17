# Parameter flow

A `mut` scalar can be read on the right of its own assignment. A `mut` receiver can be replaced and returned as a read-only view. An `own` parameter can move out and be restored on one branch, or on every pass of a loop. The checked rows include the moves and the ordered cleanup on each exit. The entry's calls with `mut` and `own` are outside this slice.
