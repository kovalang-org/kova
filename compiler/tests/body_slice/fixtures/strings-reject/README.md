# strings-reject

Each body has one error in a `match` on a `String`: no `_` arm, a string an earlier arm has, an interpolated string, a character (and `'"'`, whose fix escapes it), an integer, an integer constant, a name that would bind the value, a range of two strings (whose fix compares with `if`), a range missing a bound, a `bool` as a pattern, and `_` before another arm.
