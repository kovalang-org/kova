// Tasks on a `testing::World` run one at a time in a seeded order.
// Each task runs on a thread of its own, as on a real
// `io`, so nothing switches stacks, but only the one whose turn it is runs: the others wait
// on a condition variable of their own. The turn moves only at a switch point: a call
// through the world (`kova_sim_here`) and a block's `}`; a task that ends, or
// waits for what another task does or sleeps, gives it up. There the world's seeded
// generator picks the next among the tasks that can run, in the order they joined, so a
// seed gives one order every run; when none can, the fake clock moves to the earliest time
// one sleeps until. A task that computes with no switch point runs to its end.
//
// The tasks that take turns are those of the groups on the world, the programs of the
// world's children (`sim_process.h`), and the task that started the first of them, its root
// (in a test, the test's body). Their turns, made as a group on the world starts its first
// task or a child starts, end with the last such group, at the root's end of it, or else as
// the world is dropped: then the root alone uses the world again, and a program with no group
// on it and no child has none.

// A thread's shared holds of a `std::ReadWriteMutex` (`mutex.h`), whose list a world's turns
// keep for its root.
KOVA_STATE _Thread_local struct kova_rw_hold *kova_rw_holds;

// One task's place in its world's turns.
struct kova_turn {
    // The task, as `kova_task_now` names it while it runs (see `kova_sim_mine`).
    void *task;
    // Signalled when its turn comes.
    pthread_cond_t go;
    // It doesn't wait for another task (see `kova_sim_wait`), or for the fake clock.
    bool ready;
    // It sleeps until the fake clock reads `until` (see `kova_sim_sleep`).
    bool sleeps;
    uint64_t until;
    // While it waits, what its wait stops with: a stop that stops ends it (`kova_sim_pass`).
    const struct kova_stop *stop;
    // What it waits for, for the deadlock's panic: the line, and what it waits for and the
    // fix, each a phrase.
    const char *at;
    const char *why;
    const char *fix;
};

struct kova_turns {
    pthread_mutex_t lock;
    // The tasks that take turns, in the order they joined: the root first.
    struct kova_turn **all;
    size_t count;
    size_t capacity;
    // The task whose turn it is.
    struct kova_turn *now;
    struct kova_turn root;
    // The groups on the world that started a task and haven't ended.
    size_t groups;
    // `kova_sim_now` on the root's thread before the turns began.
    struct kova_world *outer;
    // The root's shared holds, held from before the turns began (`kova_rwmutex_check_world`).
    struct kova_rw_hold *const *root_holds;
};

// The simulated world whose turns the thread runs in: that of a task's own thread, and the
// root's while the turns last; NULL elsewhere. A wait that names no `io`, such as a
// mutex wait, finds its world here.
KOVA_STATE _Thread_local struct kova_world *kova_sim_now;

// Every task of the world waits, and none is left to wake another: on a real `io` they
// would hang. The task that waited last panics, at the line of its wait, or the first to
// wait in the order they joined when the last task to run ended instead. A block's wait
// (no `fix`) is never the cause: its tasks wait on something else, which is reported.
__attribute__((noreturn, cold, noinline)) static void kova_sim_deadlock(struct kova_turns *s) {
    struct kova_turn *t = s->now->why != NULL && s->now->fix != NULL ? s->now : NULL;
    for (size_t i = 0; i < s->count && t == NULL; i++) {
        if (s->all[i]->why != NULL && s->all[i]->fix != NULL) t = s->all[i];
    }
    if (t == NULL) kova_panic("a deadlock: every task on the testing::World waits for the tasks of its `taskgroup` (a compiler bug: a block's tasks never wait for it)", "a block's wait");
    char reason[512];
    snprintf(reason, sizeof reason, "a deadlock: every task on the testing::World waits, and none is left to wake another; this one %s: %s", t->why, t->fix);
    kova_panic(reason, t->at);
}

// Whether task `t`, which waits, can run again by the fake clock, and when, in `at`: the time
// it sleeps until, or the earliest deadline its wait stops with, whichever is first.
static bool kova_sim_wakes(const struct kova_turn *t, uint64_t *at) {
    const uint64_t deadline = kova_stop_until(t->stop);
    *at = t->sleeps && t->until < deadline ? t->until : deadline;
    return t->sleeps || deadline != UINT64_MAX;
}

// Every task waits, and some sleep or wait with a deadline: the fake clock moves to the
// earliest time one of them can run again (`kova_sim_wakes`), and each that can then runs.
// Under `s->lock`; 0 when none sleeps or has a deadline.
static size_t kova_sim_tick(struct kova_world *w, struct kova_turns *s) {
    bool any = false;
    uint64_t next = UINT64_MAX;
    uint64_t at;
    for (size_t i = 0; i < s->count; i++) {
        if (!kova_sim_wakes(s->all[i], &at) || at > next) continue;
        next = at;
        any = true;
    }
    if (!any) return 0;
    if (next > w->clock) w->clock = next;
    size_t ready = 0;
    for (size_t i = 0; i < s->count; i++) {
        struct kova_turn *t = s->all[i];
        if (kova_sim_wakes(t, &at) && at == next) {
            t->sleeps = false;
            t->ready = true;
            t->why = NULL;
            ready++;
        }
    }
    return ready;
}

// Lets task `t`, which waits (`kova_sim_wait`), run again once its turn comes: called by the
// task whose turn it is.
static void kova_sim_wake(struct kova_turn *t) {
    t->ready = true;
    t->why = NULL;
}

// The world's clock can't move and no task can run. Subscribe to every
// external stop any of the world's waits depends on, not just this task's.
// False means deadlock; true asks the caller to recheck its waits.
static bool kova_sim_await_request(struct kova_world *w, const struct kova_stop *stop) {
    struct kova_turns *s = w->turns;
    const size_t n = s == NULL ? 1 : s->count;
    struct kova_waiter *me = NULL;
    bool came = false;
    kova_word_lock_take(&kova_stop_wait_lock);
    for (size_t i = 0; i < n && !came; i++) {
        for (const struct kova_stop *x = s == NULL ? stop : s->all[i]->stop; x != NULL; x = x->parent) {
            if (x->after == NULL) continue;
            const struct kova_stop *base = x->after;
            while (base->after != NULL) base = base->after;
            if (base->made == w->id) continue;
            if (me == NULL) me = kova_waiter_mine("a wait on a testing::World");
            if (!kova_wait_link(me, base)) {
                came = true;
                break;
            }
        }
    }
    kova_word_lock_drop(&kova_stop_wait_lock);
    if (me == NULL) return false;
    if (!came) kova_park(me, UINT64_MAX);
    kova_wait_end(me);
    return true;
}

// Gives the turn, under `s->lock`, to the task the world's generator picks among those
// that can run, including the task that just ran. A stop request makes a task runnable if
// it ends that task's wait, even when the request comes from outside the simulated world.
// When none can, the fake clock moves first; none sleeping either, the thread waits for a
// request outside the turns that may end a wait (`kova_sim_await_request`); with none to come
// it is a deadlock.
static void kova_sim_pass(struct kova_world *w, struct kova_turns *s) {
    size_t ready = 0;
    for (;;) {
        for (size_t i = 0; i < s->count; i++) {
            struct kova_turn *t = s->all[i];
            if (!t->ready && kova_stop_reason(t->stop) != 0) {
                t->sleeps = false;
                kova_sim_wake(t);
            }
            ready += t->ready;
        }
        if (ready == 0) ready = kova_sim_tick(w, s);
        if (ready > 0) break;
        if (!kova_sim_await_request(w, NULL)) kova_sim_deadlock(s);
    }
    size_t k = (size_t)(kova_sim_next(&w->turn_rng) % ready);
    struct kova_turn *next = NULL;
    for (size_t i = 0; next == NULL; i++) {
        if (s->all[i]->ready && k-- == 0) next = s->all[i];
    }
    s->now = next;
    __atomic_store_n(&w->holder, kova_task_id(next->task), __ATOMIC_RELAXED);
    pthread_cond_signal(&next->go);
}

// Enter and return with `s->lock`. A real CPU task can be this world's root.
// It must not hold a real slot while a simulated child uses the real scheduler.
static void kova_sim_await(struct kova_turns *s, struct kova_turn *me) {
    struct kova_cpu_slots *cpu = NULL;
    if (s->now != me && kova_cpu_slot != NULL) {
        pthread_mutex_unlock(&s->lock);
        cpu = kova_cpu_pause();
        pthread_mutex_lock(&s->lock);
    }
    while (s->now != me) pthread_cond_wait(&me->go, &s->lock);
    if (cpu != NULL) {
        // This turn is ours. Drop the mutex, not the turn, to retake the slot.
        pthread_mutex_unlock(&s->lock);
        kova_cpu_resume(cpu);
        pthread_mutex_lock(&s->lock);
    }
}

// A switch point: the turn passes, maybe back to the task whose it was (`kova_sim_here`
// calls it).
static void kova_sim_turn(struct kova_world *w, const char *at) {
    (void)at;
    struct kova_turns *s = w->turns;
    pthread_mutex_lock(&s->lock);
    struct kova_turn *me = s->now;
    kova_sim_pass(w, s);
    kova_sim_await(s, me);
    pthread_mutex_unlock(&s->lock);
}

// The task whose turn it is, which a wait keeps to wake it with `kova_sim_wake`.
__attribute__((unused)) static struct kova_turn *kova_sim_me(struct kova_world *w) {
    return w->turns->now;
}

// Park the current task until `kova_sim_wake` or its stop makes it runnable and
// its turn comes again. The caller rechecks the wait condition in a loop. If all
// tasks wait and none can wake them, the deadlock panic uses `why`, `fix` and `at`.
// Sleeps use `kova_sim_sleep` instead.
static void kova_sim_wait(struct kova_world *w, const struct kova_stop *stop, const char *why, const char *fix, const char *at) {
    struct kova_turns *s = w->turns;
    pthread_mutex_lock(&s->lock);
    struct kova_turn *me = s->now;
    me->ready = false;
    me->stop = stop;
    me->why = why;
    me->fix = fix;
    me->at = at;
    kova_sim_pass(w, s);
    kova_sim_await(s, me);
    pthread_mutex_unlock(&s->lock);
}

// Remove a waiter if a stop ended its wait before a wake removed it.
static void kova_sim_forget(struct kova_turn **list, size_t *count, const struct kova_turn *t) {
    for (size_t i = 0; i < *count; i++) {
        if (list[i] != t) continue;
        list[i] = list[--*count];
        return;
    }
}

// Something changed for the tasks of the list: each checks again.
static void kova_sim_wake_all(struct kova_turn **list, size_t *count) {
    for (size_t i = 0; i < *count; i++) kova_sim_wake(list[i]);
    *count = 0;
}

// Without other turns, only a deadline can end this wait. Advance the clock to it.
static void kova_sim_wait_alone(struct kova_world *w, const struct kova_stop *stop, const char *why, const char *fix, const char *at) {
    const uint64_t deadline = kova_stop_until(stop);
    if (deadline == UINT64_MAX) {
        char reason[640];
        snprintf(reason, sizeof reason, "a deadlock: the task %s, and no task is left on the testing::World to end the wait: %s", why, fix);
        kova_panic(reason, at);
    }
    if (deadline > w->clock) w->clock = deadline;
}

// A sleep on a simulated world with turns (`os::sleep` calls it): the task whose turn it is waits until the fake clock reads `until`,
// which it reaches once every task waits (`kova_sim_tick`), or `stop` stops, and its turn
// comes again.
static void kova_sim_sleep(struct kova_world *w, uint64_t until, const void *stop, const char *at) {
    struct kova_turns *s = w->turns;
    pthread_mutex_lock(&s->lock);
    struct kova_turn *me = s->now;
    me->ready = false;
    me->sleeps = true;
    me->until = until;
    me->stop = stop;
    (void)at;
    kova_sim_pass(w, s);
    kova_sim_await(s, me);
    pthread_mutex_unlock(&s->lock);
}

// Joins `t`, ready, to the turns.
static void kova_sim_join(struct kova_turns *s, struct kova_turn *t, const char *at) {
    if (s->count == s->capacity) {
        s->capacity = s->capacity == 0 ? 8 : s->capacity * 2;
        s->all = kova_resize(s->all, s->capacity, sizeof *s->all, at);
    }
    s->all[s->count++] = t;
    pthread_cond_init(&t->go, NULL);
    t->ready = true;
    t->sleeps = false;
    t->stop = NULL;
    t->why = NULL;
}

// A task's thread: it waits for its turn, runs the task, and ends it (`kova_sim_end`).
static void kova_sim_main(void *job) {
    struct kova_task *t = job;
    struct kova_turns *s = t->world->turns;
    kova_sim_now = t->world;
    pthread_mutex_lock(&s->lock);
    kova_sim_await(s, t->turn);
    pthread_mutex_unlock(&s->lock);
    kova_task_run(t);
    kova_sim_now = NULL;
}

// The turns of world `w`, begun where they haven't, with the task whose turn it is, which
// alone uses the world then, as the root: the running task, as `kova_sim_mine` checked.
static struct kova_turns *kova_sim_turns(struct kova_world *w, const char *at) {
    struct kova_turns *s = w->turns;
    if (s != NULL) return s;
    s = kova_alloc(sizeof *s, at);
    *s = (struct kova_turns){0};
    pthread_mutex_init(&s->lock, NULL);
    s->root.task = kova_task_now;
    kova_sim_join(s, &s->root, at);
    s->now = &s->root;
    s->outer = kova_sim_now;
    s->root_holds = &kova_rw_holds;
    kova_sim_now = w;
    w->turns = s;
    return s;
}

// Starts `t`, spawned in a group on its world, on a thread of its own that waits for its
// turn; the first task of the world's groups begins the turns, with the task whose turn it
// is as the root.
static void kova_sim_start(struct kova_task *t, const char *at) {
    struct kova_world *w = t->world;
    struct kova_group *g = t->group;
    struct kova_turns *s = kova_sim_turns(w, at);
    if (!g->sim_started) {
        g->sim_started = true;
        s->groups++;
    }
    struct kova_turn *turn = kova_alloc(sizeof *turn, at);
    turn->task = t;
    kova_sim_join(s, turn, at);
    t->turn = turn;
    kova_thread_go(kova_sim_main, t, at);
}

// Remove a finished turn before drawing the next one. Preserve the order of the ready turns.
static void kova_sim_finish_turn(struct kova_world *w, struct kova_turns *s, struct kova_turn *me) {
    pthread_mutex_lock(&s->lock);
    size_t i = 0;
    while (s->all[i] != me) i++;
    memmove(&s->all[i], &s->all[i + 1], (s->count - i - 1) * sizeof *s->all);
    s->count--;
    kova_sim_pass(w, s);
    pthread_mutex_unlock(&s->lock);
    pthread_cond_destroy(&me->go);
    free(me);
}

// End the task in its turn, then remove the turn and pass on. Any newly admitted task
// has already joined the ready turns before the scheduler draws the next one.
static bool kova_sim_end(struct kova_task *t) {
    struct kova_world *w = t->world;
    struct kova_turns *s = w->turns;
    struct kova_turn *me = t->turn;
    const bool release = kova_task_finish(t);
    kova_sim_finish_turn(w, s, me);
    return release;
}

// The `}` of a block on a simulated world: a switch point, where the task waits while the
// block's tasks run, as `kova_group_wait`. A block that started no task is one too, in a world
// whose turn the task holds; in another's, it touches nothing there.
static void kova_sim_group_wait(struct kova_group *g) {
    struct kova_world *w = g->world;
    if (g->unfinished == 0) {
        if (__atomic_load_n(&w->holder, __ATOMIC_RELAXED) == kova_task_id(kova_task_now) && w->turns != NULL) kova_sim_turn(w, "a block's wait");
        return;
    }
    while (g->unfinished > 0) {
        g->waiter = kova_sim_me(w);
        kova_sim_wait(w, NULL, "waits for the tasks of its `taskgroup`", NULL, "a block's wait");
    }
    g->waiter = NULL;
}

// Ends world `w`'s turns, on the root's thread, once no group or child holds them: the root
// uses the world alone again.
static void kova_sim_turns_end(struct kova_world *w) {
    struct kova_turns *s = w->turns;
    kova_sim_now = s->outer;
    w->turns = NULL;
    pthread_cond_destroy(&s->root.go);
    pthread_mutex_destroy(&s->lock);
    free(s->all);
    free(s);
}

// A group on world `w` that started a task has ended: the last of the groups and children
// ends the turns, whose tasks have all ended. Only the root's thread ends a group last, as a
// child's holds the turns while it runs.
static void kova_sim_group_end(struct kova_world *w) {
    if (--w->turns->groups > 0) return;
    kova_sim_turns_end(w);
}

// The world a `std::Stop` is requested or read in: the one whose turns the thread runs in,
// else the one the task made and holds, as a test's body its `testing::World` before
// and after its blocks; NULL, the real OS's clock, outside every world.
static struct kova_world *kova_stop_requester(void) {
    if (kova_sim_now != NULL) return kova_sim_now;
    struct kova_world *w = kova_sim_held;
    if (w != NULL && __atomic_load_n(&w->holder, __ATOMIC_RELAXED) == kova_task_id(kova_task_now)) return w;
    return NULL;
}
