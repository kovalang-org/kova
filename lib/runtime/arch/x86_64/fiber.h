#ifdef KOVA_TASKS_SUSPEND
// Clang's fiber hooks need uninstrumented frames during the handoff. GCC
// only takes the plain switch above, with no supported sanitizer mode.
#ifdef __clang__
#define KOVA_FIBER_NO_SANITIZE __attribute__((disable_sanitizer_instrumentation))
#else
#define KOVA_FIBER_NO_SANITIZE
#endif

#if __has_feature(address_sanitizer)
#include <sanitizer/common_interface_defs.h>
#elif __has_feature(thread_sanitizer)
#include <sanitizer/tsan_interface.h>
#endif

// SysV's callee-saved registers and floating-point control state survive the
// call. Each suspended invocation eventually returns once on its own stack;
// in the movable runtime that can be on a different thread.
struct kova_fiber_context {
    uintptr_t sp;
    uintptr_t regs[6];
    uint32_t mxcsr;
    uint16_t x87;
#if __has_feature(address_sanitizer)
    void *fake_stack;
    const void *bottom;
    size_t size;
#elif __has_feature(thread_sanitizer)
    void *tsan;
#endif
};

_Static_assert(offsetof(struct kova_fiber_context, sp) == 0 &&
               offsetof(struct kova_fiber_context, regs) == 8 &&
               offsetof(struct kova_fiber_context, mxcsr) == 56 &&
               offsetof(struct kova_fiber_context, x87) == 60, "fiber switch layout");

// Each C unit defines its own copy; the assembler label is local to that unit.
extern __attribute__((visibility("hidden"))) void kova_fiber_swap_raw(struct kova_fiber_context *, const struct kova_fiber_context *);

__asm__(".pushsection .text\n"
        ".local kova_fiber_swap_raw\n"
        ".type kova_fiber_swap_raw,@function\n"
        "kova_fiber_swap_raw:\n"
        "  movq %rsp, 0(%rdi)\n"
        "  movq %rbx, 8(%rdi)\n"
        "  movq %rbp, 16(%rdi)\n"
        "  movq %r12, 24(%rdi)\n"
        "  movq %r13, 32(%rdi)\n"
        "  movq %r14, 40(%rdi)\n"
        "  movq %r15, 48(%rdi)\n"
        "  stmxcsr 56(%rdi)\n"
        "  fnstcw 60(%rdi)\n"
        "  ldmxcsr 56(%rsi)\n"
        "  fldcw 60(%rsi)\n"
        "  movq 48(%rsi), %r15\n"
        "  movq 40(%rsi), %r14\n"
        "  movq 32(%rsi), %r13\n"
        "  movq 24(%rsi), %r12\n"
        "  movq 16(%rsi), %rbp\n"
        "  movq 8(%rsi), %rbx\n"
        "  movq 0(%rsi), %rsp\n"
        "  ret\n"
        ".size kova_fiber_swap_raw, .-kova_fiber_swap_raw\n"
        ".popsection\n");

// Keep the switching frame on the real stack and do not instrument accesses
// between the sanitizer notification and the actual register/stack switch.
__attribute__((noinline)) KOVA_FIBER_NO_SANITIZE
static void kova_fiber_swap(struct kova_fiber_context *from, const struct kova_fiber_context *to, bool last) {
#if __has_feature(address_sanitizer)
    __sanitizer_start_switch_fiber(last ? NULL : &from->fake_stack, to->bottom, to->size);
#else
    (void)last;
#endif
#if __has_feature(thread_sanitizer)
    // These stacks run in sequence on one native thread. Only the switch
    // orders them; publication from other threads still needs real synchronization.
    __tsan_switch_to_fiber(to->tsan, 0);
#endif
    kova_fiber_swap_raw(from, to);
#if __has_feature(address_sanitizer)
    __sanitizer_finish_switch_fiber(from->fake_stack, NULL, NULL);
#endif
}

KOVA_FN struct kova_fiber_context kova_fiber_enter(char *bottom, size_t size, void (*entry)(void)) {
    // `ret` enters with %rsp == 8 (mod 16), as if entered by `call`. The entry
    // must switch out on completion, never return or unwind off this stack.
    void *top = bottom + size; // The entry frame leaves the top 16-byte aligned.
    uintptr_t *sp = (uintptr_t *)top - 2;
    sp[0] = (uintptr_t)entry;
    sp[1] = 0;
    struct kova_fiber_context ctx = {.sp = (uintptr_t)sp};
    __asm__ volatile("stmxcsr %0; fnstcw %1" : "=m"(ctx.mxcsr), "=m"(ctx.x87));
#if __has_feature(address_sanitizer)
    ctx.bottom = bottom;
    ctx.size = size;
#elif __has_feature(thread_sanitizer)
    ctx.tsan = __tsan_create_fiber(0);
#endif
    return ctx;
}

// GCC and Clang split stacks keep their current segment and stack limit in
// native thread state, not in the registers kova_fiber_swap_raw saves. Neither
// compiler exposes -fsplit-stack to the preprocessor. This companion of
// __morestack is linked with the GNU split-stack runtime when it is used.
extern void __morestack_get_guard(void) __attribute__((weak));
// LeakSanitizer doesn't look for pointers on a fiber's stack. GCC's alone sets no macro the
// build can refuse (`os/linux/io_backend.h`) and adds no code but its runtime's, found here.
#ifndef __clang__
extern void __lsan_do_leak_check(void) __attribute__((weak));
#endif

KOVA_FN bool kova_fiber_abi_supported(void) {
    if (__morestack_get_guard != NULL) return false;
#ifndef __clang__
    if (__lsan_do_leak_check != NULL) return false;
#endif
    // A loader or host could turn on CET even when this file has no SHSTK bit.
    return kova_sys_shadow_stack_off();
}
#endif
