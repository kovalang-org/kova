# operators

Operators declared on a record of the file and used by bodies whose parameters and locals are of that record: `+` and `-` between records (one operator's body using another), `*` and `/` scaling a record by a `u64` on the right, `k * v` and a literal on either side of `*`, a literal divisor, unary `-`, a `/` of two records that gives a `u64`, and compound assignments through them, a literal taking the scaling type. The declarations are taken as the recorded signatures give them: their own checks are the declaration pass's.
