#include "c.h"
#include <stdatomic.h>

static atomic_size_t running, peak;

void enter(void) {
    const size_t n = atomic_fetch_add(&running, 1) + 1;
    size_t seen = atomic_load(&peak);
    while (seen < n && !atomic_compare_exchange_weak(&peak, &seen, n)) {}
}

void leave(void) {
    atomic_fetch_sub(&running, 1);
}

size_t take_peak(void) {
    return atomic_exchange(&peak, 0);
}
