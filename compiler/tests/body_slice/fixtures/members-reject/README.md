# members-reject

Each body has its errors of a member or a call on a value: a field a record lacks (on a value and on a field of one), a method named without its parentheses, a function with parameters named as a field, a function the record lacks (as a value and on a line of its own, with the record's functions as the fix), a field called, the wrong argument count and a mismatched argument of a call on a value, a call on a value of a function that returns nothing, and a mismatched argument and the wrong argument count of a call through a function value. On integer and `bool` locals: a field of a `u64` parameter, of a parenthesised one and chained (reported once, at the first field), a field of a `bool`, and calls of a local that holds no function, with an argument that runs an operator, with literals, with an unknown name and with no arguments on a line of its own.

What of members the slice leaves out is in [members](../members/README.md).
