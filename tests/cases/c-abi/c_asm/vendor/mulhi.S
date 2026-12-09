// The high half of a 128-bit product, by the x86-64 instruction `mul`: a C function of the
// System V ABI, `a` in rdi, `b` in rsi, the result in rax.
#include "asm.h"

#if !defined(__x86_64__)
#error "mulhi.S is x86-64 assembly"
#endif

    .text
FUNCTION(mul_high)
    mov %rdi, %rax
    mul %rsi
    mov %rdx, %rax
    ret
END(mul_high)

// The stack is not executable: with no such note the linker makes it so.
    .section .note.GNU-stack, "", @progbits
