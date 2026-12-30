// Q229 has not given exports real Io yet; exercise the same call scope directly.
#define _GNU_SOURCE
#include <assert.h>
#include <stdatomic.h>
#include "runtime/object.c"

#define SITE "CPU slots library probe"

static pthread_t host;
static struct kova_waiter *waiter;
static atomic_bool ran, resumed;

static void start(void *self, void *task) {
    (void)self;
    kova_os_task_pool(task, SITE);
}

static void spawn(struct kova_group *group, void (*run)(struct kova_task *)) {
    kova_spawn(group, kova_alloc(sizeof(struct kova_task), SITE), run, NULL, NULL, false, SITE);
}

static void helped(struct kova_task *task) {
    (void)task;
    assert(kova_cpu_slot != NULL && kova_cpu_slot == kova_cpu_current());
    atomic_store(&ran, true);
}

// A synchronous callback borrows the slot saved by the call out to C.
static void callback(void) {
    struct kova_cpu_slots *cpu = kova_cpu_current();
    assert(cpu != NULL && kova_cpu_slot == cpu && kova_foreign_cpu == NULL);
    kova_native_cpu_pause();
    assert(kova_cpu_slot == NULL && kova_foreign_cpu == cpu);
    bool reentry = kova_native_c_enter();
    assert(reentry && kova_cpu_slot == cpu && kova_foreign_cpu == NULL);
    kova_native_c_leave(reentry);
    assert(kova_cpu_slot == NULL && kova_foreign_cpu == cpu);
    kova_native_cpu_resume();
    assert(kova_cpu_slot == cpu && kova_foreign_cpu == NULL);
}

static void park(struct kova_task *task) {
    (void)task;
    pthread_t self = pthread_self();
    assert(!pthread_equal(host, self));
    waiter = kova_waiter_mine(SITE);
    kova_park(waiter, UINT64_MAX);
    assert(pthread_equal(self, pthread_self()));
    assert(kova_cpu_slot != NULL && kova_cpu_slot == kova_cpu_current());
    callback();
    atomic_store(&resumed, true);
}

static void wake(struct kova_task *task) {
    (void)task;
    kova_notify(waiter);
    struct kova_cpu_slots *cpu = kova_cpu_slot;
    // End only after the original stack asks for its slot.
    bool queued;
    do {
        kova_word_lock_take(&cpu->lock);
        queued = cpu->woken.first != NULL;
        kova_word_lock_drop(&cpu->lock);
        if (!queued) sched_yield();
    } while (!queued);
}

int main(void) {
    host = pthread_self();
    struct kova_group group;
    bool reentry = kova_native_c_enter();
    assert(!reentry);
    callback();
    assert(kova_usable_cpus() == 1);
    kova_group_open(&group, NULL, start, NULL, false);
    spawn(&group, helped);
    // No worker can start while the host holds the only slot. At join the
    // host can help, or can yield it if this run has passed the quantum.
    assert(!atomic_load(&ran));
    kova_group_end(&group);
    assert(atomic_load(&ran));

    kova_group_open(&group, NULL, start, NULL, false);
    spawn(&group, park);
    spawn(&group, wake);
    // Model the host blocking in C. The parked task must resume on its original
    // thread; the host joins without a slot.
    kova_native_cpu_pause();
    kova_group_end(&group);
    assert(kova_foreign_cpu == kova_cpu_current());
    kova_native_cpu_resume();
    assert(atomic_load(&resumed));
    struct kova_cpu_slots *cpu = kova_cpu_current();
    kova_native_c_leave(reentry);
    assert(kova_cpu_slot == NULL && kova_foreign_cpu == NULL);
    // All workers have joined. Check the balance before another call resets it.
    assert(cpu->limit == 1 && cpu->running == 0);
    assert(cpu->ready.first == NULL && cpu->woken.first == NULL && cpu->woken_count == 0);
    return 0;
}
