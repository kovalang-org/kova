# Rejected fixed-call modes

Compares marker errors and edits, including `own` on a read-only operand, and receiver permission and arrow errors. A same-call overlap beats a missing ownership marker. A mistyped argument leaves its original owner live. An owning receiver moves before the other operands run; a later nested call cannot move the place an earlier operand will borrow.
