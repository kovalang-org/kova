# Comparison visibility and recursion

A private `<` that implements `std::Order` is available across modules, but a comparison declared in a test file is not. The missing operand and the unsigned bound comparison check that an earlier refusal doesn't suppress later diagnostics. The full diagnostic check also rejects recursive comparisons through `!=` and `<=`, preserving the written operand order even when the call would reverse its parameters.
