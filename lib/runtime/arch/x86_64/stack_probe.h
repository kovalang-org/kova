// `__chkstk`, which code for Windows calls (`os/windows/support.c`). There a stack grows a page at a time, as its guard
// page is touched: so a function whose frame is over a page calls this first, which touches each page of it in order and
// moves nothing. The frame's size is in `rax`. It keeps every register but the flags. An overflow faults in here, so
// a trace has to find the caller.
__asm__(".text\n.globl __chkstk\n.p2align 4\n.def __chkstk; .scl 2; .type 32; .endef\n"
        ".seh_proc __chkstk\n__chkstk:\n"
        "  pushq %rcx\n  .seh_stackalloc 8\n  pushq %rax\n  .seh_stackalloc 8\n  .seh_endprologue\n"
        "  leaq 24(%rsp), %rcx\n  cmpq $0x1000, %rax\n  jb 2f\n"
        "1: subq $0x1000, %rcx\n  orl $0, (%rcx)\n  subq $0x1000, %rax\n  cmpq $0x1000, %rax\n  ja 1b\n"
        "2: subq %rax, %rcx\n  orl $0, (%rcx)\n  popq %rax\n  popq %rcx\n  ret\n"
        ".seh_endproc\n");
