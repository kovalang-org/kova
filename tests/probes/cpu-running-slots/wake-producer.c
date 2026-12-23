// Keep a bounded queue of CPU jobs until a notified task resumes. Logical time makes every job
// older than the wake by quanta, which must not put it first: started jobs are stacks.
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

#define SITE "CPU wake producer probe"

enum { depth = 8, max_admissions = 100 };
static atomic_uint admitted, started;
static atomic_bool resumed;
static _Atomic(struct kova_waiter *) sleeper;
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

// Leave exactly one slot in contention, even under a wider CPU mask.
static void occupy(struct kova_task *task) {
    (void)task;
    pthread_mutex_lock(&surplus_lock);
    while (!done) pthread_cond_wait(&surplus_changed, &surplus_lock);
    pthread_mutex_unlock(&surplus_lock);
}

static void wait_for_notification(struct kova_task *task) {
    (void)task;
    struct kova_waiter *me = kova_waiter_mine(SITE);
    atomic_store(&sleeper, me);
    kova_park(me, UINT64_MAX);
    assert(atomic_load(&started) == 1 && "a stack that can go on must go before tasks that haven't started");
    atomic_store(&resumed, true);
}

static void work(struct kova_task *task) {
    (void)task;
    const unsigned n = atomic_fetch_add(&started, 1) + 1;
    // Before handing off, let the producer restore the full backlog.
    while (atomic_load(&admitted) < n + depth - 1 && !atomic_load(&resumed)) sched_yield();
    if (n == 1) {
        atomic_fetch_add(&elapsed_ns, 2 * KOVA_CPU_QUANTUM_NS);
        kova_notify(atomic_load(&sleeper));
        struct kova_cpu_slots *cpu = kova_cpu_slot;
        for (;;) {
            kova_word_lock_take(&cpu->lock);
            const bool waiting = cpu->woken.first != NULL;
            kova_word_lock_drop(&cpu->lock);
            if (waiting) break;
            sched_yield();
        }
    }
    atomic_fetch_add(&elapsed_ns, 2 * KOVA_CPU_QUANTUM_NS);
}

int main(void) {
    struct kova_group surplus, notified, jobs;
    kova_group_open(&surplus, NULL, start, NULL, false);
    kova_group_open(&notified, NULL, start, NULL, false);
    kova_group_open(&jobs, NULL, start, NULL, false);
    for (size_t i = 1; i < kova_usable_cpus(); i++) spawn(&surplus, occupy);
    spawn(&notified, wait_for_notification);
    while (atomic_load(&sleeper) == NULL) sched_yield();

    for (unsigned n = 0; !atomic_load(&resumed);) {
        const unsigned running = atomic_load(&started);
        const unsigned finished = running == 0 ? 0 : running - 1;
        if (n - finished == depth) {
            sched_yield();
            continue;
        }
        assert(n < max_admissions && "queued tasks starved the notified stack");
        spawn(&jobs, work);
        atomic_store(&admitted, ++n);
    }
    kova_group_end(&jobs);
    kova_group_end(&notified);

    pthread_mutex_lock(&surplus_lock);
    done = true;
    pthread_cond_broadcast(&surplus_changed);
    pthread_mutex_unlock(&surplus_lock);
    kova_group_end(&surplus);
}
