#ifdef KOVA_SYS_UNWINDS
// The table walk already leaves the interrupted frame, including a leaf's link register.
#define KOVA_FAULT_RETURN(ret, ip, f, fault, fp, floor, hi) ((void)(ip), (void)(f), (void)(floor), (void)(hi))

// System DLLs sign return addresses (pacibsp). A trace needs the address,
// not a return through it. XPACLRI is a hint on CPUs without pointer authentication.
__attribute__((unused)) static inline uint64_t kova_arm_pc(uint64_t lr) {
    register uint64_t link __asm__("x30") = lr;
    __asm__("hint #7" : "+r"(link));
    return link;
}

#else
// Sets `ret` to the return address whose call the faulting function was at, where the fault came
// before it made its frame (`trace.h`). A call (`bl`, `blr`) writes no memory, so it never faults:
// its callee's prologue does, and until that has stored its frame record, the link register holds
// the return. A Kova function's faults storing the record, `stp x29, x30, [sp, #n]` (or its
// pre-indexed form), or, where its frame is of a page or more, touching a page on the way down,
// `str xzr, [sp, #n]`. C may first store other registers it saves, by any of several instructions,
// so there the return counts unless the innermost record holds it already: once C has made a call
// of its own, the link register holds an address in C, which no row of the table has. `ip`: the
// faulting instruction's bytes; `f`: the row of the PC table it is in, or NULL; `fp`: the innermost
// frame record, or 0; `floor`: the lowest address of the stack that may be read, which only
// x86-64 needs.
#define KOVA_FAULT_RETURN(ret, ip, f, fault, fp, floor, hi)                                        \
    do {                                                                                           \
        const uint32_t kova_word = *(const uint32_t *)(const void *)(ip);                          \
        const uint32_t kova_record = kova_word & 0xffc07fff; /* stp x29, x30, [sp, #n], any n */   \
        if ((f) == NULL) {                                                                         \
            const bool kova_stored = (fp) != 0 && (hi) - (fp) >= 16 && ((const uintptr_t *)(fp))[1] == (fault)->link;\
            if (!kova_stored) (ret) = (fault)->link;                                               \
        } else if (kova_record == 0xa9007bfd || kova_record == 0xa9807bfd) (ret) = (fault)->link;  \
        else if ((kova_word & 0xffc003ff) == 0xf90003ff) (ret) = (fault)->link;                    \
    } while (0)

#endif

// The stack pointer, which needs no frame of its own as `__builtin_frame_address` does.
__attribute__((always_inline, unused)) static inline uintptr_t kova_stack_pointer(void) {
    uintptr_t sp;
    __asm__("mov %0, sp" : "=r"(sp));
    return sp;
}
