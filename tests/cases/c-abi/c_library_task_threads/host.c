#include <stdio.h>

#include "task_threads.h"

#ifdef __has_feature
#if __has_feature(address_sanitizer)
// AddressSanitizer keeps freed memory from reuse, by default up to 256 MiB of it: the growth
// would be that, not the threads'.
const char *__asan_default_options(void);
const char *__asan_default_options(void) {
    return "quarantine_size_mb=0";
}
#endif
#endif

// Each task has ended before the next starts, its thread soon after. Kept until the call
// returns, the threads would hold about 16 KiB each on macOS (the `pthread_t` page), 64 MiB for
// 4,000: a call that reaps them as it goes holds far less, whatever the count.
int main(void) {
    const uint64_t held = held_after_tasks(4100);
    if (held >= 16 * 1024) {
        fprintf(stderr, "a call of 4000 tasks held %llu KiB more\n", (unsigned long long)held);
        return 1;
    }
    puts("a call of 4000 tasks holds no memory per ended task");
    return 0;
}
