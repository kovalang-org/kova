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
    assert(atomic_load(&turns) == young_turns);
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
            kova_word_lock_take(&cpu->lock);
            const bool waiting = cpu->woken.first != NULL;
            kova_word_lock_drop(&cpu->lock);
            if (waiting) break;
            sched_yield();
        }
        const unsigned n = atomic_fetch_add(&turns, 1) + 1;
        assert(n < max_turns && "wakes starved the queued release task");
        // The first wake to pass the release task over does so at 0. No turn before this one left
        // a stack, so the task is due a quantum later.
        if (n == young_turns - 1) atomic_store(&elapsed_ns, KOVA_CPU_QUANTUM_NS - 1);
        if (n == young_turns) atomic_store(&elapsed_ns, KOVA_CPU_QUANTUM_NS);
        kova_park(me, UINT64_MAX);
    }
    // Only one leg needs a final wake. It still owns its waiter at this point.
    if (!atomic_exchange(&draining, true)) kova_notify(peer);
}

static void ping(struct kova_task *task) { (void)task; ping_pong(0); }
static void pong(struct kova_task *task) { (void)task; ping_pong(1); }

static void at_us(long us) { atomic_store(&elapsed_ns, us * 1000); }

// Eight stacks wait on two slots. A turn whose task goes on holds the next one back until each
// stack could have had a quantum; one whose task has ended goes on with the next task until its
// quantum is used up, and holds the next back for one quantum.
static void check_turns(void) {
    struct kova_group group;
    kova_group_open(&group, NULL, start, NULL, false);
    struct kova_task tasks[5] = {0};
    struct kova_cpu_wake stacks[16] = {0};
    struct kova_cpu_slots cpu = {.limit = 2, .running = 2};
    for (int i = 0; i < 5; i++) {
        tasks[i].group = &group;
        tasks[i].cpu_ready.task = &tasks[i];
        kova_cpu_push(&cpu, &cpu.ready, &tasks[i].cpu_ready);
    }
    for (int i = 0; i < 8; i++) kova_cpu_push(&cpu, &cpu.woken, &stacks[i].ready);
    int woken = 0;
#define TAKES_STACK() do { \
        assert(kova_cpu_take(&cpu, NULL) == &stacks[woken].ready); \
        kova_cpu_push(&cpu, &cpu.woken, &stacks[8 + woken++].ready); \
    } while (0)
#define TAKES_TASK(n) assert(kova_cpu_take(&cpu, NULL) == &tasks[n].cpu_ready && cpu.turn == tasks[n].cpu_ready.turn)
    at_us(0);
    TAKES_STACK();
    at_us(999);
    TAKES_STACK();
    at_us(1000);
    TAKES_TASK(0);
    at_us(1100);
    TAKES_STACK();
    at_us(6099);
    TAKES_STACK();
    at_us(6100);
    TAKES_TASK(1);
    cpu.turn = 0; // Its task ends.
    at_us(6200);
    TAKES_TASK(2);
    cpu.turn = 0;
    at_us(7099);
    TAKES_TASK(3);
    cpu.turn = 0;
    at_us(9500);
    TAKES_STACK();
    at_us(10499);
    TAKES_STACK();
    at_us(10500);
    TAKES_TASK(4);
    assert(cpu.ready.first == NULL && cpu.woken_count == 8 && group.ready == NULL);
    at_us(0);
}

int main(void) {
    check_turns();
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
