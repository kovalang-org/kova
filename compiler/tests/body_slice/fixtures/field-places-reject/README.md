# Invalid field assignment places

The checker rejects writes through a read-only parameter or an immutable local. Path lookup rejects a missing field before looking at the right-hand side, and rejects projecting through a scalar. It also rejects taking the address of a read-only parameter's field or returning the address of a local's field. The driver compares the ordered diagnostics and fixes.
