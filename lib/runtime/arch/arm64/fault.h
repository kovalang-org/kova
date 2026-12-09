// Where a fault interrupted the thread (`kova_on_fault`), for a trace to start there: the
// instruction, stack and frame pointers, the link register, which holds a function's return
// address until its frame record does, and, for a stack overflow, the lowest address of the
// stack a trace may read, else 0 (`kova_on_fault`).
struct kova_fault_regs {
    uintptr_t ip, sp, fp, lr, floor;
};
#define KOVA_FAULT_REGISTERS(context, regs)                                                        \
    do {                                                                                           \
        kova_sys_fault_registers(context, &(regs).ip, &(regs).sp, &(regs).fp);                      \
        (regs).lr = kova_sys_fault_link(context);                                                  \
    } while (0)

// Sets `ret` to the return address whose call the faulting function was at, where the fault came
// before it made its frame (`trace.h`). A call (`bl`, `blr`) writes no memory, so it never faults:
// its callee's prologue does, storing its frame record, `stp x29, x30, [sp, #n]` (or its
// pre-indexed form, as C writes it), or, in a Kova function's frame of a page or more, touching a
// page on the way down, `str xzr, [sp, #n]`. Until the record is stored, the link register holds
// the return. `ip`: the faulting instruction's bytes; `f`: the row of the PC table it is in, or
// NULL. Macros, as x86-64's are.
#define KOVA_FAULT_RETURN(ret, ip, f, fault, hi)                                                   \
    do {                                                                                           \
        const uint32_t kova_word = *(const uint32_t *)(const void *)(ip);                          \
        const uint32_t kova_record = kova_word & 0xffc07fff; /* stp x29, x30, [sp, #n], any n */   \
        (void)(hi);                                                                                \
        if (kova_record == 0xa9007bfd || kova_record == 0xa9807bfd) (ret) = (fault)->lr;           \
        else if ((f) != NULL && (kova_word & 0xffc003ff) == 0xf90003ff) (ret) = (fault)->lr;       \
    } while (0)
