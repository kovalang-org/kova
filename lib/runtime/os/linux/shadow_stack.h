// Linux's shadow-stack check for the fiber switch (`os/sys.h`). Kernels without ARCH_SHSTK_STATUS
// reject it with EINVAL: no shadow stack either.
#if defined(KOVA_INTERNAL_IO_EPOLL) && defined(__x86_64__)
#include <asm/prctl.h>

#ifndef ARCH_SHSTK_STATUS
#define ARCH_SHSTK_STATUS 0x5005
#endif

KOVA_FN bool kova_sys_shadow_stack_off(void) {
    unsigned long features = 0;
    return syscall(SYS_arch_prctl, ARCH_SHSTK_STATUS, &features) < 0 ? errno == EINVAL : features == 0;
}
#endif

// arm64's, the Guarded Control Stack: on in a process whose every object is marked for it, or
// whatever the markings when the C library is told to (glibc's `glibc.cpu.aarch64_gcs=3`).
// Kernels without PR_GET_SHADOW_STACK_STATUS reject it with EINVAL: no shadow stack either.
#if defined(KOVA_INTERNAL_IO_EPOLL) && defined(__aarch64__)
#ifndef PR_GET_SHADOW_STACK_STATUS
#define PR_GET_SHADOW_STACK_STATUS 74
#endif

KOVA_FN bool kova_sys_shadow_stack_off(void) {
    unsigned long status = 0;
    return prctl(PR_GET_SHADOW_STACK_STATUS, &status, 0L, 0L, 0L) < 0 ? errno == EINVAL : (status & 1) == 0;
}
#endif
