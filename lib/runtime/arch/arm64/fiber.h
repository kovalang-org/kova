#ifdef KOVA_INTERNAL_IO_EPOLL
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

// AAPCS64's callee-saved registers survive the call: x19–x28, the frame pointer x29, the link
// register x30, the stack pointer and the low halves of v8–v15 (d8–d15), with the floating-point
// control register (rounding, flush to zero). x18, the platform's register, is never touched.
// Each suspended invocation eventually returns once on its own stack; no suspended stack migrates.
struct kova_fiber_context {
    uintptr_t sp;
    uintptr_t regs[12];
    uint64_t fregs[8];
    uint64_t fpcr;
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
               offsetof(struct kova_fiber_context, fregs) == 104 &&
               offsetof(struct kova_fiber_context, fpcr) == 168, "fiber switch layout");

// Each C unit defines its own copy; the assembler labels are local to that unit. `bti c` (a no-op
// on a core without BTI) lets a linker's veneer reach it by an indirect branch. Writing FPCR can
// stall the core, so the switch writes it only when the two fibers' differ. A fresh fiber's
// switch returns to `kova_fiber_start`, which calls the entry in x19 with a zero link register,
// as x86-64's enters with a zero return address: a frame walk or unwinder ends there.
extern __attribute__((visibility("hidden"))) void kova_fiber_swap_raw(struct kova_fiber_context *, const struct kova_fiber_context *);
extern __attribute__((visibility("hidden"))) void kova_fiber_start(void);

__asm__(".pushsection .text\n"
        ".p2align 2\n"
        ".local kova_fiber_swap_raw\n"
        ".type kova_fiber_swap_raw,%function\n"
        "kova_fiber_swap_raw:\n"
        "  hint #34\n"
        "  mov x9, sp\n"
        "  str x9, [x0, #0]\n"
        "  stp x19, x20, [x0, #8]\n"
        "  stp x21, x22, [x0, #24]\n"
        "  stp x23, x24, [x0, #40]\n"
        "  stp x25, x26, [x0, #56]\n"
        "  stp x27, x28, [x0, #72]\n"
        "  stp x29, x30, [x0, #88]\n"
        "  stp d8, d9, [x0, #104]\n"
        "  stp d10, d11, [x0, #120]\n"
        "  stp d12, d13, [x0, #136]\n"
        "  stp d14, d15, [x0, #152]\n"
        "  mrs x9, fpcr\n"
        "  str x9, [x0, #168]\n"
        "  ldr x10, [x1, #168]\n"
        "  cmp x9, x10\n"
        "  b.eq 1f\n"
        "  msr fpcr, x10\n"
        "1:\n"
        "  ldp d14, d15, [x1, #152]\n"
        "  ldp d12, d13, [x1, #136]\n"
        "  ldp d10, d11, [x1, #120]\n"
        "  ldp d8, d9, [x1, #104]\n"
        "  ldp x29, x30, [x1, #88]\n"
        "  ldp x27, x28, [x1, #72]\n"
        "  ldp x25, x26, [x1, #56]\n"
        "  ldp x23, x24, [x1, #40]\n"
        "  ldp x21, x22, [x1, #24]\n"
        "  ldp x19, x20, [x1, #8]\n"
        "  ldr x9, [x1, #0]\n"
        "  mov sp, x9\n"
        "  ret\n"
        ".size kova_fiber_swap_raw, .-kova_fiber_swap_raw\n"
        ".p2align 2\n"
        ".local kova_fiber_start\n"
        ".type kova_fiber_start,%function\n"
        "kova_fiber_start:\n"
        "  mov x16, x19\n"
        "  mov x30, xzr\n"
        "  br x16\n"
        ".size kova_fiber_start, .-kova_fiber_start\n"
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
    // The switch's `ret` reaches `kova_fiber_start` with sp at the stack's top, 16-byte aligned
    // as a call needs, and zero frame pointer and link register, which end a walk of the frame
    // chain. `br x16` is a call's landing under BTI. The entry must switch out on completion,
    // never return or unwind off this stack.
    char *top = bottom + size; // The mapping and both lengths are page-aligned.
    struct kova_fiber_context ctx = {.sp = (uintptr_t)top};
    ctx.regs[0] = (uintptr_t)entry;
    ctx.regs[11] = (uintptr_t)kova_fiber_start;
    __asm__ volatile("mrs %0, fpcr" : "=r"(ctx.fpcr));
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

// This switch doesn't move arm64's shadow stack, the Guarded Control Stack, with the stack: a
// process the C library turned it on for runs on threads.
KOVA_FN bool kova_fiber_abi_supported(void) {
    if (__morestack_get_guard != NULL) return false;
#ifndef __clang__
    if (__lsan_do_leak_check != NULL) return false;
#endif
    return kova_sys_shadow_stack_off();
}
#endif
