// The runtime where tasks suspend (`KOVA_TASKS_SUSPEND`) and nothing of the epoll backend is built: a
// transport of one thread that supplies what `os/sys.h` lists and no more, as a system with a single
// thread would. The stress suite's patterns run on it, `main` a task as well, but the two that hold a
// thread. A queue of tasks to start, a list of parked ones and a loop: no descriptor is waited for.
#define KOVA_TASKS_SUSPEND 1
#define main stress_main
#include "os/stress_test.c"
#undef main
// The stress suite's own names its file.
#undef CHECK
#define CHECK(ok) check((ok), "in suspend_test.c, " #ok, __LINE__)

struct toy_fiber {
    struct kova_fiber_context context;
    struct kova_fiber_guard guard;
    struct kova_io_locals locals;
    struct kova_task *job; // NULL for `main`'s.
    bool done;
};

struct toy_wait {
    struct kova_waiter waiter; // First: one's address is the other's.
    struct toy_fiber *fiber;
    uint64_t until; // 0 once woken.
    struct toy_wait *next;
};

struct kova_io_worker {
    struct kova_wait_wake wake;
    struct kova_task *first, *last;
    struct toy_wait *parked; // The first to park first.
};

static struct kova_io_worker toy;
static struct kova_group toy_root;
static struct kova_fiber_context toy_loop;
static struct toy_fiber *toy_running;
static size_t toy_stacks, toy_most_stacks; // Those in use, and the most at once.

// ── The stacks ──────────────────────────────────────────────────────────────────────────────
static void toy_run(struct toy_fiber *f) {
    const struct kova_io_locals outer = kova_io_save();
    toy_running = f;
    kova_io_restore(f->locals);
    kova_io_guard = &f->guard;
    kova_fiber_swap(&toy_loop, &f->context, false);
    kova_io_guard = NULL;
    toy_running = NULL;
    kova_io_restore(outer);
    if (!f->done) return;
    kova_stack_asked = (struct kova_stack_room){0};
    CHECK(munmap((void *)f->guard.lo, f->guard.size + KOVA_STACK_SIZE) == 0);
    free(f);
    toy_stacks--;
}

static void toy_main(void);

static void toy_entry(void) {
    struct toy_fiber *f = toy_running;
    if (f->job != NULL) kova_task_run(f->job);
    else toy_main();
    f->done = true;
    kova_fiber_swap(&f->context, &toy_loop, true);
    kova_invariant_trap();
}

static void toy_start(struct kova_task *t) {
    const size_t page = (size_t)sysconf(_SC_PAGESIZE);
    char *stack = mmap(NULL, page + KOVA_STACK_SIZE, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (stack == MAP_FAILED || mprotect(stack, page, PROT_NONE) != 0) kova_panic("no stack", here);
    struct toy_fiber *f = kova_alloc(sizeof *f, here);
    *f = (struct toy_fiber){.context = kova_fiber_enter(stack + page, KOVA_STACK_SIZE, toy_entry),
                            .guard = {(uintptr_t)stack, page}, .locals = {.caller = here}, .job = t};
    if (++toy_stacks > toy_most_stacks) toy_most_stacks = toy_stacks;
    toy_run(f);
}

// ── What the interface asks for ─────────────────────────────────────────────────────────────
static void toy_cpu(void *self, void *job) {
    (void)self;
    kova_io_enqueue(job, here);
}

// A `cpu` block's tasks take the same queue, so none needs a thread or a CPU slot.
KOVA_SYS void kova_io_open(struct kova_group *g, bool real_io, const char *at) {
    (void)at;
    if (g->world != NULL) return;
    g->io_worker = &toy;
    if (!real_io) g->start = toy_cpu;
}

KOVA_SYS void kova_io_enqueue(struct kova_task *t, const char *at) {
    (void)at;
    if (toy.last != NULL) toy.last->queued = t;
    else toy.first = t;
    toy.last = t;
}

// The join of a `cpu` block runs the block's own tasks that haven't started.
KOVA_SYS struct kova_task *kova_io_help(struct kova_group *g) {
    if (!g->cpu || !kova_cpu_has_room()) return NULL;
    struct kova_task *before = NULL, *t = toy.first;
    while (t != NULL && t->group != g) {
        before = t;
        t = t->queued;
    }
    if (t == NULL) return NULL;
    if (before != NULL) before->queued = t->queued;
    else toy.first = t->queued;
    if (toy.last == t) toy.last = before;
    t->queued = NULL;
    return t;
}

KOVA_SYS void kova_io_end(struct kova_group *g) {
    (void)g;
}

static void toy_suspend(struct toy_wait *w) {
    w->fiber = toy_running;
    struct toy_wait **end = &toy.parked;
    while (*end != NULL) end = &(*end)->next;
    *end = w;
    w->fiber->locals = kova_io_save();
    kova_fiber_swap(&w->fiber->context, &toy_loop, false);
}

static bool toy_park(struct kova_waiter *me, const struct kova_stop *stop, const char *at) {
    (void)stop;
    (void)at;
    toy_suspend((struct toy_wait *)me);
    return true;
}

KOVA_SYS void kova_io_park_notified(struct kova_word_lock *lock, struct kova_waiter **subscription, const struct kova_stop *stop, const char *at) {
    struct toy_wait w = {.waiter = {.owner = &toy.wake, .active = true}, .until = UINT64_MAX};
    kova_park_source(lock, subscription, &w.waiter, stop, toy_park, at);
}

KOVA_SYS void kova_io_park_until(const struct kova_stop *stop, uint64_t until, const char *at) {
    (void)at;
    struct toy_wait w = {.waiter = {.owner = &toy.wake, .active = true}, .until = until};
    if (kova_wait_begin(&w.waiter, stop) == 0) toy_suspend(&w);
    else kova_wait_retire(&w.waiter);
}

// Every wake comes from a task, and the loop empties the inbox after each.
KOVA_SYS bool kova_wake_is_local(const struct kova_wait_wake *wake) {
    CHECK(wake == &toy.wake);
    return true;
}

KOVA_SYS bool kova_io_defer_cpu_start(struct kova_task *t) {
    (void)t;
    CHECK(!"a CPU slot");
    return false;
}

KOVA_SYS bool kova_io_c_call(void (*run)(void *), void *args, const char *at) {
    (void)run;
    (void)args;
    (void)at;
    return false;
}

#ifdef KOVA_TRACE
KOVA_SYS void kova_io_task_site(const struct kova_io_site *site) {
    (void)site;
}

KOVA_SYS void kova_io_hold_word_wait(void) {
    CHECK(!"a lock that isn't free");
}
#endif

// ── The loop ────────────────────────────────────────────────────────────────────────────────
// One task to start and one to go on with a turn, until none is left.
static void toy_turns(void) {
    for (;;) {
        struct kova_waiter *woken;
        while ((woken = toy.wake.pending) != NULL) {
            kova_wake_unlink(woken);
            if (woken->notified || kova_stop_reason(woken->stop) != 0)
                ((struct toy_wait *)woken)->until = 0;
        }
        uint64_t next = UINT64_MAX;
        const uint64_t now = kova_sys_monotonic();
        struct toy_wait **link = &toy.parked;
        for (; *link != NULL; link = &(*link)->next) {
            const uint64_t stop = kova_stop_until((*link)->waiter.stop);
            const uint64_t due = stop < (*link)->until ? stop : (*link)->until;
            if (due <= now) break;
            if (due < next) next = due;
        }
        struct toy_wait *w = *link;
        struct kova_task *t = toy.first;
        if (w != NULL) {
            *link = w->next;
            kova_wait_retire(&w->waiter);
            toy_run(w->fiber);
        }
        if (t != NULL) {
            toy.first = t->queued;
            if (toy.first == NULL) toy.last = NULL;
            t->queued = NULL;
            toy_start(t);
        }
        if (w != NULL || t != NULL) continue;
        if (toy.parked == NULL) return;
        if (next == UINT64_MAX) kova_panic("every task waits for another", here);
        kova_sys_wait(NULL, NULL, 0, next);
    }
}

// ── The run ─────────────────────────────────────────────────────────────────────────────────
static size_t slept[3], slept_count;

// The later a task is spawned the sooner it wakes; the last to wake fails, and the group's stop
// ends the sleep of an hour.
static bool sleeper(struct job *j) {
    if (j->index == 3) {
        CHECK(kova_os_sleep(NULL, stop_of(j), UINT64_C(3600000000000), here) == KOVA_CANCELLED);
        return false;
    }
    errno = (int)j->index + 1;
    CHECK(kova_os_sleep(NULL, stop_of(j), (3 - j->index) * 20000000, here) == 0);
    CHECK(errno == (int)j->index + 1);
    slept[slept_count++] = j->index;
    return j->index == 0;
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

static void toy_main(void) {
    size_t leaves = 0;
    struct kova_group *root = open_group(false);
    spawn(root, tree, &leaves, 10);
    CHECK(!end_group(root));
    CHECK(leaves == 1024 && kova_task_now == NULL);
    // `main`'s alone.
    CHECK(toy_most_stacks == 1);
    for (int io = 0; io < 2; io++) {
        slept_count = 0;
        struct kova_group *g = open_group(io);
        for (size_t i = 0; i < 4; i++) spawn(g, sleeper, NULL, i);
        CHECK(end_group(g));
        CHECK(slept_count == 3 && slept[0] == 2 && slept[1] == 1 && slept[2] == 0);
        guarded.mutex = kova_os_rwmutex_new(here);
        fill(&guarded.rec, guarded.n = 0);
        g = open_group(io);
        for (size_t i = 0; i < 4; i++) spawn(g, holder, NULL, i);
        CHECK(!end_group(g));
        CHECK(guarded.n == 2);
        kova_os_rwmutex_free(guarded.mutex, here);
        for (size_t i = 0; i < sizeof tests / sizeof tests[0]; i++) {
            if (tests[i].run != test_halt_polled && tests[i].run != test_race) tests[i].run(io);
        }
    }
}

int main(void) {
    kova_start();
    if (!kova_fiber_abi_supported()) {
        fprintf(stderr, "this process can't switch stacks\n");
        return 1;
    }
    kova_io_group = &toy_root;
    toy_start(NULL);
    toy_turns();
    if (failures != 0) return 1;
    printf("runtime suspend: every pattern passed\n");
    return 0;
}
