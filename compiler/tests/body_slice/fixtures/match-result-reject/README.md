# Result match repairs

The checks compare missing and redundant null arms, non-results, a return of the value from an error arm, and Rust's result patterns. A misplaced wildcard, a wrong error enum and a return of the value compete in the same match. The repairs preserve the success arm and its comments when a match cannot take an error, and remove dead code after a nested choice whose branches both leave.
