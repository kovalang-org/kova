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

// From a naked entry whose first argument is the new stack's top. `run(top, old)` returns the stack
// pointer to restore before `finish(top)`. Emscripten checks each write against the current limits.
#ifdef __EMSCRIPTEN__
#define KOVA_STACK_ENTER "local.get 0\ni32.const 1\ncall kova_js_limits\n"
#define KOVA_STACK_LEAVE "i32.const 0\ni32.const 0\ncall kova_js_limits\n"
#else
#define KOVA_STACK_ENTER ""
#define KOVA_STACK_LEAVE ""
#endif
#define KOVA_STACK_RUN(run, finish) \
    __asm__("local.get 0\n" \
            "global.get __stack_pointer\n" \
            KOVA_STACK_ENTER \
            "local.get 0\n" \
            "global.set __stack_pointer\n" \
            "call " #run "\n" \
            KOVA_STACK_LEAVE \
            "global.set __stack_pointer\n" \
            "local.get 0\n" \
            "call " #finish "\n" \
            "return")

// Has the linker keep the function `f` where this is kept: Kova's leaves a weak export out that nothing reaches.
#define KOVA_REACHES(f) __asm__ volatile("i32.const " #f "\ndrop")
