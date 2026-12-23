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
// its callee's prologue does, and until that has stored its frame record, the link register holds
// the return. A Kova function's faults storing the record, `stp x29, x30, [sp, #n]` (or its
// pre-indexed form), or, where its frame is of a page or more, touching a page on the way down,
// `str xzr, [sp, #n]`. C may first store other registers it saves, by any of several instructions,
// so there the return counts unless the innermost record holds it already: once C has made a call
// of its own, the link register holds an address in C, which no row of the table has. `ip`: the
// faulting instruction's bytes; `f`: the row of the PC table it is in, or NULL; `fp`: the innermost
// frame record, or 0.
#define KOVA_FAULT_RETURN(ret, ip, f, fault, fp, hi)                                               \
    do {                                                                                           \
        const uint32_t kova_word = *(const uint32_t *)(const void *)(ip);                          \
        const uint32_t kova_record = kova_word & 0xffc07fff; /* stp x29, x30, [sp, #n], any n */   \
        if ((f) == NULL) {                                                                         \
            const bool kova_stored = (fp) != 0 && (hi) - (fp) >= 16 && ((const uintptr_t *)(fp))[1] == (fault)->lr; \
            if (!kova_stored) (ret) = (fault)->lr;                                                 \
        } else if (kova_record == 0xa9007bfd || kova_record == 0xa9807bfd) (ret) = (fault)->lr;    \
        else if ((kova_word & 0xffc003ff) == 0xf90003ff) (ret) = (fault)->lr;                      \
    } while (0)

// The stack pointer, which needs no frame of its own as `__builtin_frame_address` does.
__attribute__((always_inline, unused)) static inline uintptr_t kova_stack_pointer(void) {
    uintptr_t sp;
    __asm__("mov %0, sp" : "=r"(sp));
    return sp;
}
