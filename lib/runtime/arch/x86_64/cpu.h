#include <cpuid.h>

// One turn of a spin: tells the core the thread waits, which frees it for its other thread.
static inline void kova_spin(void) {
    __builtin_ia32_pause();
}

// Before a clock read that must come after this thread's stores are seen (`kova_stop_cancel`):
// nothing, as the store to order is a locked read-modify-write, which completes only once it is
// visible, and the vDSO's `clock_gettime` reads the time stamp counter after `lfence` or with
// `rdtscp`, which wait for every earlier instruction to complete.
static inline void kova_clock_after_stores(void) {
}

// How many bytes the registers take that the system has enabled, saved for a handler of faults; 0 where the processor
// doesn't say. Slow under a hypervisor, which answers `cpuid` itself.
static inline unsigned kova_registers_size(void) {
    unsigned a, size, c, d;
    return __get_cpuid_count(13, 0, &a, &size, &c, &d) ? size : 0;
}

// Local-exec TLS: read the thread pointer anew for this access (arch/thread.h).
#define KOVA_LOCAL_EXEC(p, name) \
    __asm__ volatile("movq %%fs:0, %0\n\tleaq " #name "@tpoff(%0), %0" : "=r"(p))
