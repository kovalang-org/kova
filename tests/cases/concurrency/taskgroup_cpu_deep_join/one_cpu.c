// Run on one CPU slot whatever the host has, so each task a cpu task starts waits for its slot.
// Pin before the executable first uses its CPU scheduler.
#define _GNU_SOURCE
#include <errno.h>
#include <sched.h>
#include <stdlib.h>

__attribute__((constructor)) static void one_cpu(void) {
    // The kernel's mask can exceed CPU_SETSIZE even with one allowed CPU.
    for (int n = CPU_SETSIZE; n <= 8 * 1024 * 1024; n *= 2) {
        cpu_set_t *mask = CPU_ALLOC(n);
        if (mask == NULL) abort();
        const size_t bytes = CPU_ALLOC_SIZE(n);
        if (sched_getaffinity(0, bytes, mask) == 0) {
            int cpu = 0;
            while (cpu < n && !CPU_ISSET_S(cpu, bytes, mask)) cpu++;
            if (cpu == n) abort();
            CPU_ZERO_S(bytes, mask);
            CPU_SET_S(cpu, bytes, mask);
            if (sched_setaffinity(0, bytes, mask) != 0) abort();
            CPU_FREE(mask);
            return;
        }
        if (errno != EINVAL) abort();
        CPU_FREE(mask);
    }
    abort();
}



#include <pthread.h>

size_t thread_id(void) {
    return (size_t)pthread_self();
}
