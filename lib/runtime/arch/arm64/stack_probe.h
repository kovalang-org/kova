// `__chkstk`, which code for Windows calls, as on x86-64 (`arch/x86_64/stack_probe.h`). The frame's size is in `x15`, in
// units of 16 bytes. It changes `x16`, `x17` and the flags alone.
__asm__(".text\n.globl __chkstk\n.p2align 2\n.def __chkstk; .scl 2; .type 32; .endef\n__chkstk:\n"
        "  lsl x16, x15, #4\n  mov x17, sp\n"
        "1: sub x17, x17, #4096\n  subs x16, x16, #4096\n  ldr xzr, [x17]\n  b.gt 1b\n  ret\n");
