#define STEP 3
.text
.globl increment
.type increment, @function
increment:
    lea STEP(%rdi), %eax
    ret
.size increment, .-increment
.section .note.GNU-stack,"",@progbits
