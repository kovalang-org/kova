# Writable results

A fixed function hands out a scalar or plain record from a mutable parameter. The `in` argument need not be the first. The caller can copy the result, change the whole scalar with `.*`, or change a field of the record as it stands. A scalar given to a call is copied before a later argument or the callee changes its backing place. A comparison also copies its left operand before the right one changes the place. An effectful right side runs before the destination call.

The direct scalar return compares its signature and facts. Rows that forward or call a writable result still compare trees only; dropping a store's call binding must change the compared row. The startup wrapper, unsealed bodies and bodies with by-address parameters do not compare graphs.
