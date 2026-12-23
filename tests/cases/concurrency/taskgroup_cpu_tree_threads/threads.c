#include "c.h"
#include <stdatomic.h>

static atomic_uint round = 1;
static atomic_size_t threads;
static _Thread_local unsigned seen;

void saw_thread(void) {
    const unsigned now = atomic_load(&round);
    if (seen == now) return;
    seen = now;
    atomic_fetch_add(&threads, 1);
}

size_t take_threads(void) {
    atomic_fetch_add(&round, 1);
    const size_t n = atomic_exchange(&threads, 0);
#ifdef __has_feature
#if __has_feature(thread_sanitizer) || __has_feature(address_sanitizer)
    return 0 * n;
#endif
#endif
    return n;
}
