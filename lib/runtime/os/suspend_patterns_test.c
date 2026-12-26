// The patterns that a transport's test runs, where tasks suspend and one thread has them all (`os/linux/suspend_test.c`,
// `os/browser_tasks_test.c`): the stress suite's, but the two that hold a thread, and what such a transport may get
// wrong beside them.
#define main stress_main
#include "os/stress_test.c"
#undef main
// The stress suite's own names its file.
#undef CHECK
#define CHECK(ok) check((ok), "in " __FILE_NAME__ ", " #ok, __LINE__)

// Where a run that hangs can't be asked how far it was, its transport's test says which pattern begins.
#ifndef KOVA_TEST_BEGIN
#define KOVA_TEST_BEGIN(name) ((void)0)
#endif

enum { SLEEP_STEP = 20000000 };

static size_t slept[3], slept_count;
static uint64_t slept_from, slept_by; // Before the first sleep, and once all three have begun.

// The later a task is spawned the sooner it wakes; the last to wake fails, and the group's stop
// ends the sleep of an hour.
static bool sleeper(struct job *j) {
    if (j->index == 0) slept_from = kova_sys_monotonic();
    if (j->index == 3) {
        slept_by = kova_sys_monotonic();
        CHECK(kova_os_sleep(NULL, stop_of(j), UINT64_C(3600000000000), here) == KOVA_CANCELLED);
        return false;
    }
#ifndef KOVA_TEST_NO_ERRNO // of a system without C's errors
    errno = (int)j->index + 1;
#endif
    CHECK(kova_os_sleep(NULL, stop_of(j), (3 - j->index) * SLEEP_STEP, here) == 0);
#ifndef KOVA_TEST_NO_ERRNO
    CHECK(errno == (int)j->index + 1);
#endif
    slept[slept_count++] = j->index;
    return slept_count == 3;
}

// Where the machine held the thread up for a whole step between two sleeps, the later one may rightly end
// later: that says nothing of the order, so the tasks sleep once more.
static void test_sleepers(bool io) {
    do {
        slept_count = 0;
        struct kova_group *g = open_group(io);
        for (size_t i = 0; i < 4; i++) spawn(g, sleeper, NULL, i);
        CHECK(end_group(g));
        CHECK(slept_count == 3);
    } while (slept_by - slept_from >= SLEEP_STEP);
    CHECK(slept[0] == 2 && slept[1] == 1 && slept[2] == 0);
}

// Two write and two read, each asleep with the lock held, so the others wait for it: what the runtime
// keeps for the task is its own again after.
static bool holder(struct job *j) {
    const bool writes = j->index % 2 == 0;
    void *const task = kova_task_now;
    struct kova_rw_hold h = {.state = guarded.mutex};
    if (writes) kova_rwmutex_lock(guarded.mutex, here);
    else kova_rwmutex_lock_shared(&h, here);
    CHECK(whole(&guarded.rec, guarded.n));
    if (writes) fill(&guarded.rec, ++guarded.n);
    kova_caller = task;
    CHECK(kova_os_sleep(NULL, stop_of(j), 1000000, here) == 0);
    CHECK(kova_task_now == task && kova_caller == task && kova_rw_holds == (writes ? NULL : &h));
    CHECK(whole(&guarded.rec, guarded.n));
    if (writes) kova_rwmutex_unlock(guarded.mutex);
    else kova_rwmutex_unlock_shared(&h);
    return false;
}

// Work divided in two at each level, one half at a time (`limit: 1`): joins that only parked would
// hold a stack each.
static bool tree(struct job *j) {
    size_t *leaves = j->test;
    if (j->index == 0) {
        *leaves = 1;
        return false;
    }
    size_t half[2] = {0};
    void *const task = kova_task_now;
    struct kova_group *g = kova_core_group_open(root_cap, 1, false, here);
    for (size_t i = 0; i < 2; i++) spawn(g, tree, &half[i], j->index - 1);
    CHECK(!end_group(g));
    CHECK(kova_task_now == task);
    *leaves = half[0] + half[1];
    return false;
}

// `stacks`, the most in use at once so far.
static void test_patterns(const size_t *stacks) {
    size_t leaves = 0;
    struct kova_group *root = open_group(false);
    spawn(root, tree, &leaves, 10);
    CHECK(!end_group(root));
    CHECK(leaves == 1024 && kova_task_now == NULL);
    // `main`'s alone.
    CHECK(*stacks == 1);
    for (int io = 0; io < 2; io++) {
        KOVA_TEST_BEGIN("sleep");
        test_sleepers(io);
        KOVA_TEST_BEGIN("sleep with a lock");
        guarded.mutex = kova_os_rwmutex_new(here);
        fill(&guarded.rec, guarded.n = 0);
        struct kova_group *g = open_group(io);
        for (size_t i = 0; i < 4; i++) spawn(g, holder, NULL, i);
        CHECK(!end_group(g));
        CHECK(guarded.n == 2);
        kova_os_rwmutex_free(guarded.mutex, here);
        for (size_t i = 0; i < sizeof tests / sizeof tests[0]; i++) {
#ifndef KOVA_TEST_NO_PIPES
            if (tests[i].run == test_race) continue;
#endif
            if (tests[i].run == test_halt_polled) continue;
            KOVA_TEST_BEGIN(tests[i].name);
            tests[i].run(io);
        }
    }
}
