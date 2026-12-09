// Reproduce the one-slot wake ping-pong with real parked stacks. Control only
// the clock so neither a slow TSan run nor a fast plain run changes the order.
#define _GNU_SOURCE
#include <assert.h>
#include <stdatomic.h>
#include <time.h>

static atomic_long elapsed_ns;

static int probe_clock_gettime(clockid_t clock, struct timespec *now) {
    if (clock != CLOCK_MONOTONIC) return clock_gettime(clock, now);
    *now = (struct timespec){.tv_sec = 1, .tv_nsec = atomic_load(&elapsed_ns)};
    return 0;
}

#define clock_gettime probe_clock_gettime
#include "runtime/object.c"
#undef clock_gettime

#define SITE "CPU wake ping-pong probe"

enum { young_turns = 3, max_turns = 100 };
static atomic_uint turns;
static atomic_bool release_queued, released, draining;
static _Atomic(struct kova_waiter *) legs[2];
static pthread_mutex_t surplus_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t surplus_changed = PTHREAD_COND_INITIALIZER;
static bool done;

static void start(void *self, void *task) {
    (void)self;
    kova_os_task_pool(task, SITE);
}

static void spawn(struct kova_group *group, void (*run)(struct kova_task *)) {
    kova_spawn(group, kova_alloc(sizeof(struct kova_task), SITE), run, NULL, NULL, false, SITE);
}

// Under a wider mask, occupy all but one slot in non-cooperating work.
static void occupy(struct kova_task *task) {
    (void)task;
    pthread_mutex_lock(&surplus_lock);
    while (!done) pthread_cond_wait(&surplus_changed, &surplus_lock);
    pthread_mutex_unlock(&surplus_lock);
}

static void release(struct kova_task *task) {
    (void)task;
    assert(atomic_load(&turns) == young_turns + 1);
    atomic_store(&released, true);
}

static void ping_pong(unsigned leg) {
    struct kova_waiter *me = kova_waiter_mine(SITE);
    atomic_store(&legs[leg], me);
    if (leg == 0) kova_park(me, UINT64_MAX);
    while (!atomic_load(&release_queued)) sched_yield();
    struct kova_waiter *peer = atomic_load(&legs[1 - leg]);
    assert(peer != NULL);
    while (!atomic_load(&released)) {
        kova_notify(peer);
        // Force the wake to contend for our slot before we give it up.
        struct kova_cpu_slots *cpu = kova_cpu_slot;
        for (;;) {
            pthread_mutex_lock(&cpu->lock);
            const bool waiting = cpu->woken.first != NULL;
            pthread_mutex_unlock(&cpu->lock);
            if (waiting) break;
            sched_yield();
        }
        const unsigned n = atomic_fetch_add(&turns, 1) + 1;
        assert(n < max_turns && "wakes starved the queued release task");
        // Set the next wake's time. Exactly one quantum of advantage still goes to the wake.
        if (n == young_turns - 1) atomic_store(&elapsed_ns, KOVA_CPU_QUANTUM_NS);
        if (n == young_turns) atomic_store(&elapsed_ns, KOVA_CPU_QUANTUM_NS + 1);
        kova_park(me, UINT64_MAX);
    }
    // Only one leg needs a final wake. It still owns its waiter at this point.
    if (!atomic_exchange(&draining, true)) kova_notify(peer);
}

static void ping(struct kova_task *task) { (void)task; ping_pong(0); }
static void pong(struct kova_task *task) { (void)task; ping_pong(1); }

static void check_timestamp_limit(void) {
    struct kova_task task = {.cpu_ready = {.task = &task, .queued_at = UINT64_MAX - 1}};
    struct kova_cpu_wake wake = {.ready.queued_at = UINT64_MAX};
    struct kova_cpu_slots cpu = {
        .ready = {&task.cpu_ready, &task.cpu_ready},
        .woken = {&wake.ready, &wake.ready},
    };
    assert(kova_cpu_take(&cpu, NULL) == &wake.ready);
}

int main(void) {
    check_timestamp_limit();
    struct kova_group surplus, peers, releaser;
    kova_group_open(&surplus, NULL, start, NULL, false);
    kova_group_open(&peers, NULL, start, NULL, false);
    kova_group_open(&releaser, NULL, start, NULL, false);
    for (size_t i = 1; i < kova_usable_cpus(); i++) spawn(&surplus, occupy);
    spawn(&peers, ping);
    spawn(&peers, pong);
    while (atomic_load(&legs[1]) == NULL) sched_yield();
    spawn(&releaser, release);
    atomic_store(&release_queued, true);
    kova_group_end(&peers);
    kova_group_end(&releaser);

    pthread_mutex_lock(&surplus_lock);
    done = true;
    pthread_cond_broadcast(&surplus_changed);
    pthread_mutex_unlock(&surplus_lock);
    kova_group_end(&surplus);
}
