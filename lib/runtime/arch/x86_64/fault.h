// Where a fault interrupted the thread (`kova_on_fault`), for a trace to start there: the
// instruction, stack and frame pointers, and, for a stack overflow, the lowest address of the
// stack a trace may read, else 0 (`kova_on_fault`).
struct kova_fault_regs {
    uintptr_t ip, sp, fp, floor;
};
#define KOVA_FAULT_REGISTERS(context, regs) kova_sys_fault_registers(context, &(regs).ip, &(regs).sp, &(regs).fp)

// Sets `ret` to the return address whose call the faulting function was at, where the fault
// came before it made its frame or as it made a call (`trace.h`): before its frame is made, by
// `push rbp`, its caller's return address is on top of the stack, from `floor` up to `hi`; a call
// that faulted pushing its return names its own line. `ip`: the faulting instruction's bytes; `f`:
// the row of the PC table it is in, or NULL. Macros, as the development runtime is built without
// optimization and inlines no function.
#define KOVA_FAULT_RETURN(ret, ip, f, fault, hi)                                                   \
    if ((ip)[0] == 0x55 && (fault)->sp >= (fault)->floor && (hi) - (fault)->sp >= 8)             \
        (ret) = *(const uintptr_t *)(fault)->sp;                                                 \
    else if ((f) != NULL && (ip)[0] == 0xe8) (ret) = (fault)->ip + 5; /* call rel32 */           \
    else if ((f) != NULL && (ip)[0] == 0x41 && (ip)[1] == 0xff && (ip)[2] == 0xd3)                \
        (ret) = (fault)->ip + 3 /* call r11 */
