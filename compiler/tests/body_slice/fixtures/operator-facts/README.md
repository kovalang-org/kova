# operator-facts

Compare a declared `+=` and a builtin `+%=` in the same fact packet. Both visit the destination before the right operand without a synthetic call occurrence. The declared update's right operand is a commuted multiplication: the scalar is visited before the record but uses the second formal's copy contract. Reach is derived from the checked bodies, including the operator used only through compound assignment.
