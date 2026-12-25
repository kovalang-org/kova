// WebAssembly has no faults a program could see, so a trace never starts at one.
#define KOVA_FAULT_RETURN(ret, ip, f, fault, fp, floor, hi) ((void)(ip), (void)(f), (void)(floor), (void)(hi))

// The stack pointer into linear memory, where C keeps a local whose address is taken; the engine keeps
// every other local, and return addresses, on a stack of its own that no program can see.
__asm__(".globaltype __stack_pointer, i32\n");
__attribute__((always_inline, unused)) static inline uintptr_t kova_stack_pointer(void) {
    uintptr_t sp;
    __asm__ volatile("global.get __stack_pointer\nlocal.set %0" : "=r"(sp));
    return sp;
}
