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

// For a switch to another stack (`os/browser/tasks.h`): what the caller has in its own frame it keeps, as it finds
// that by an address it holds, but until it puts the pointer back it may not return.
__attribute__((always_inline, unused)) static inline void kova_stack_pointer_set(uintptr_t sp) {
    __asm__ volatile("local.get %0\nglobal.set __stack_pointer" : : "r"(sp));
}

// Has the linker keep the function `f` where this is kept: Kova's leaves a weak export out that nothing reaches.
#define KOVA_REACHES(f) __asm__ volatile("i32.const " #f "\ndrop")
