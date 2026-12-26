// The high half of a 128-bit product. The arguments arrive in rcx and rdx on Windows,
// rdi and rsi on System V. The result goes in rax.
#include "asm.h"

#if !defined(__x86_64__)
#error "mulhi.S is x86-64 assembly"
#endif

    .text
#ifdef _WIN32
    .globl mul_high
mul_high:
    mov %rcx, %rax
    mul %rdx
    mov %rdx, %rax
    ret
#else
FUNCTION(mul_high)
    mov %rdi, %rax
    mul %rsi
    mov %rdx, %rax
    ret
END(mul_high)

// The stack is not executable: with no such note the linker makes it so.
    .section .note.GNU-stack, "", @progbits
#endif
