# exprs

Constants worked out from operators, conversions and other constants, and bodies over every integer width with checked, wrapping, bitwise, shift and comparison operators, `-`, `!`, `~`, `&&`, `||` and conversions, plus a body spine of `--depth` (by default 32,768) checked operators. The constant spine is half as deep: the existing compiler works a constant out on the native stack, and a 32,768-operator one overflows it.
