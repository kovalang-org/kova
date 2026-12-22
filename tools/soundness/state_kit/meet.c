// Makes the tasks of a group overlap, each on a thread of its own. Without it one worker often takes them all, one after another, and
// the thread sanitizer sees no race. Relaxed atomics only: they order nothing, so they hide nothing.
#include "c.h"
#include <stdatomic.h>
#include <time.h>

static _Atomic unsigned long started, spawned;

static unsigned long get(_Atomic unsigned long *p) { return atomic_load_explicit(p, memory_order_relaxed); }

static void nap(void) {
    struct timespec half_ms = {0, 500000};
    nanosleep(&half_ms, 0);
}

// At the start of a task: keep its thread until none has been started or spawned for 40 naps.
void meet_task(void) {
    atomic_fetch_add_explicit(&started, 1, memory_order_relaxed);
    unsigned long was = 0;
    int quiet = 0;
    for (int i = 0; i < 1600 && quiet < 40; i++) {
        unsigned long now = get(&started) + get(&spawned);
        quiet = now == was ? quiet + 1 : 0;
        was = now;
        nap();
    }
}

// In the parent, after a statement with n spawns: wait until they run.
void meet_spawn(uint32_t n) {
    unsigned long want = atomic_fetch_add_explicit(&spawned, n, memory_order_relaxed) + n;
    for (int i = 0; i < 400 && get(&started) < want; i++) nap();
    if (get(&started) < want) atomic_store_explicit(&spawned, get(&started), memory_order_relaxed);
}
