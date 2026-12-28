#include "c.h"
#include <stddef.h>
#include <stdlib.h>

static uint64_t count, last;

#ifdef COUNT_STRING_ALLOCATIONS
// Under a sanitizer, whose allocator calls a hook for each block it gives, `realloc`'s too: on
// every system, where a linker's `--wrap` is GNU's alone.
int __sanitizer_install_malloc_and_free_hooks(void (*malloc_hook)(const volatile void *, size_t),
                                              void (*free_hook)(const volatile void *));

static void counted(const volatile void *p, size_t n) {
    (void)p;
    count++;
    last = n;
}

// The sanitizer installs none without both.
static void freed(const volatile void *p) {
    (void)p;
}

__attribute__((constructor)) static void count_allocations(void) {
    if (!__sanitizer_install_malloc_and_free_hooks(counted, freed)) abort();
}
#endif

bool counting_allocations(void) {
#ifdef COUNT_STRING_ALLOCATIONS
    return true;
#else
    return false;
#endif
}

uint64_t allocation_count(void) {
    return count;
}

uint64_t last_allocation(void) {
    return last;
}
