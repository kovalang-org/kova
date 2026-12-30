#include "c.h"
#include <stdbool.h>

#if defined(__linux__) && !defined(__GLIBC__) && !defined(__ANDROID__)
extern bool mi_is_in_heap_region(const void *p) __attribute__((weak));
#endif

int uses_expected_heap(const void *p) {
#if defined(__linux__) && !defined(__GLIBC__) && !defined(__ANDROID__)
    // The ordinary musl cross build uses one heap. Observe it without pulling in the archive.
    return mi_is_in_heap_region && mi_is_in_heap_region(p);
#else
    // On glibc, Android and macOS, C and Kova use separate heaps.
    (void)p;
    return 1;
#endif
}
