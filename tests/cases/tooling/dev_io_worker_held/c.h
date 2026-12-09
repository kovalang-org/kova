#include <stdint.h>
#include <time.h>

// The calling thread's CPU time in nanoseconds: what the I/O watchdog charges a task's turn.
static inline int64_t thread_cpu_ns(void) {
    struct timespec t;
    clock_gettime(CLOCK_THREAD_CPUTIME_ID, &t);
    return (int64_t)t.tv_sec * 1000000000 + t.tv_nsec;
}
