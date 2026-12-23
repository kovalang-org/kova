// A `taskgroup` block's group, a local of the block: the capability its tasks start on, as
// its `self` and its table's `start`, and the tasks whose results its `}` writes, in the
// order they were spawned. A task whose line writes nothing frees its record as it ends,
// but the first to fail, whose error the `}` returns (`kova_task_finish`): so a block that runs
// for ever, as a server's, holds only the records of the tasks still running. The tasks
// that haven't ended are counted under `lock`; the last to end wakes the block's wait.
struct kova_group {
    void *self;
    void (*start)(void *self, void *job);
    struct kova_word_lock lock;
    // The owner waiting for the tasks to end, parked; NULL while not subscribed.
    struct kova_waiter *parked;
    // Tasks not yet finished, including pending tasks and their cleanup on cancellation.
    size_t unfinished;
    // Free slots, or SIZE_MAX for an uncapped group; pending tasks have not yet been
    // submitted to the scheduler. Their queue is separate from the order of results.
    size_t slots;
    struct kova_task *pending;
    struct kova_task *tail;
    // The tasks whose results its `}` writes, `kept`.
    struct kova_task *first;
    struct kova_task *last;
    // The first task under `try` to fail, in time: the error the block's `}` returns.
    struct kova_task *failed;
    // The simulated world it is on, whose turns its tasks run in; NULL on a real `io` or
    // `cpu`. The turns order every step on a simulated world.
    struct kova_world *world;
    bool sim_started;
    // The task whose turn waits for the tasks to end, in a simulated world.
    struct kova_turn *waiter;
    // Stops as the group cancels its tasks: every capability a `spawn` line gives them is
    // narrowed by it (`kova_narrow`).
    struct kova_stop stop;
    // Its cancel ends the tasks that haven't started: they never start (`kova_task_run`).
    bool skip;
    bool cpu;
#ifdef KOVA_INTERNAL_IO_EPOLL
    // The worker on which this group was opened. The outermost group may
    // dispatch children elsewhere; its body and result writes stay here.
    struct kova_io_worker *io_worker;
#endif
};

#ifdef KOVA_INTERNAL_IO_EPOLL
static void kova_io_enqueue(struct kova_task *t, const char *at);
static void kova_io_end(struct kova_group *g);
static bool kova_io_defer_cpu_start(struct kova_task *t);
#endif

// Tasks on a simulated world, at the end.
static void kova_sim_start(struct kova_task *t, const char *at);
static bool kova_sim_end(struct kova_task *t);
static void kova_sim_group_wait(struct kova_group *g);
static void kova_sim_group_end(struct kova_world *w);
static void kova_sim_wake(struct kova_turn *t);

struct kova_cpu_queue {
    struct kova_cpu_ready *first, *last;
};

struct kova_cpu_wake {
    struct kova_cpu_ready ready;
    bool granted;
};

// Slots belong to the scheduler, not the thread supply. `running` includes handoffs
// to threads that haven't reached their job yet. No path under this lock takes a group
// or wait-source lock; a spawn or promotion can submit with its group locked.
struct kova_cpu_slots {
    pthread_mutex_t lock;
    pthread_cond_t changed;
    size_t limit, running;
    struct kova_cpu_queue ready, woken;
    // The switch-point fast path only reads this, without locking. Zero means no demand.
    uint64_t switch_at;
};

#ifndef KOVA_LIBRARY
KOVA_STATE struct kova_cpu_slots kova_program_cpu = {
    .lock = PTHREAD_MUTEX_INITIALIZER, .changed = PTHREAD_COND_INITIALIZER,
};
#endif
KOVA_STATE _Thread_local struct kova_cpu_slots *kova_cpu_slot;

// The group on a capability: its `self`, its table's `start`, and its `world()`.
KOVA_FN void kova_group_open(struct kova_group *g, void *self, void (*start)(void *, void *), void *world, bool io_capable) {
#ifdef KOVA_INTERNAL_IO_EPOLL
    g->io_worker = NULL;
#endif
    g->self = self;
    g->start = start;
    g->lock = (struct kova_word_lock)KOVA_WORD_LOCK_INIT;
    g->parked = NULL;
    g->unfinished = 0;
    g->slots = SIZE_MAX;
    g->pending = NULL;
    g->tail = NULL;
    g->first = NULL;
    g->last = NULL;
    g->failed = NULL;
    g->world = world;
    g->sim_started = false;
    g->waiter = NULL;
    g->stop = (struct kova_stop){.until = UINT64_MAX, .world = world, .due = KOVA_CANCELLED};
    g->skip = false;
    g->cpu = !io_capable && world == NULL;
}

// Applied at open, before the group is visible to any task.
KOVA_FN void kova_group_limit(struct kova_group *g, size_t n, const char *at) {
    if (n == 0) kova_panic("taskgroup limit must be positive", at);
    g->slots = n;
}

// A capability, at `cap`, given to a task of group `g` on a `spawn` line, narrowed into `n`
// (see `struct kova_narrowed`): gives the copy, which the task is given.
KOVA_FN void *kova_narrow(struct kova_narrowed *n, const void *cap, struct kova_group *g) {
    memcpy(n->cap, cap, sizeof n->cap);
    n->stop = (struct kova_stop){.until = UINT64_MAX, .world = g->world, .parent = n->cap[1], .group = &g->stop, .due = KOVA_CANCELLED};
    n->cap[1] = &n->stop;
    return n->cap;
}

// Once a task has ended, its result is dropped unless its `}` wrote it.
static void kova_task_drop_result(struct kova_task *t) {
    if (!t->taken && t->drop != NULL) t->drop(t);
}

static void kova_task_free(struct kova_task *t) {
    kova_task_drop_result(t);
    free(t);
}

// Submit to the scheduler without yielding. A queued task keeps the location of its
// `spawn` even when a different thread starts it.
static void kova_task_start(struct kova_group *g, struct kova_task *t) {
    const char *outer = kova_caller;
    kova_caller = t->at;
    g->start(g->self, t);
    kova_caller = outer;
}

static void kova_task_discard(struct kova_task *t) {
    t->taken = true;
    if (t->discard != NULL) t->discard(t);
}

// Stop admitted tasks and detach pending tasks for disposal outside the group lock.
static struct kova_task *kova_group_cancel_locked(struct kova_group *g) {
    __atomic_store_n(&g->skip, true, __ATOMIC_RELEASE);
    kova_stop_cancel(&g->stop, KOVA_CANCELLED, g->world);
    struct kova_task *t = g->pending;
    g->pending = NULL;
    g->tail = NULL;
    return t;
}

static size_t kova_group_discard(struct kova_task *t) {
    size_t n = 0;
    while (t != NULL) {
        struct kova_task *next = t->queued;
        kova_task_discard(t);
        if (!t->kept) kova_task_free(t);
        t = next;
        n++;
    }
    return n;
}

// Once a record is counted as finished, no cleanup of its arguments can outlive the
// group. Reuse an admitted task's place for the oldest pending record, if any. Dispatch
// under the lock so starts cannot overtake each other or race detachment on cancellation.
static void kova_group_done(struct kova_group *g, size_t n, bool admitted) {
    kova_word_lock_take(&g->lock);
    if (admitted && g->slots != SIZE_MAX) {
        struct kova_task *next = g->pending;
        if (next != NULL) {
            g->pending = next->queued;
            if (g->pending == NULL) g->tail = NULL;
            next->queued = NULL;
            kova_task_start(g, next);
        } else g->slots++;
    }
    g->unfinished -= n;
    if (g->unfinished == 0 && g->waiter != NULL) kova_sim_wake(g->waiter);
    // A parked joiner has given up its CPU slot. Promoted tasks are already
    // runnable on the scheduler and do not need to wake it early.
    if (g->unfinished == 0 && g->parked != NULL) kova_notify(g->parked);
    kova_word_lock_drop(&g->lock);
}

KOVA_RT void kova_group_cancel(struct kova_group *g) {
    kova_word_lock_take(&g->lock);
    struct kova_task *pending = kova_group_cancel_locked(g);
    kova_word_lock_drop(&g->lock);
    if (pending != NULL) kova_group_done(g, kova_group_discard(pending), false);
}

// Record the first failure, discard any cancelled pending tasks, and release this task's
// place. Returns whether the runner still owns its record. Drop the result before closing
// out the group, but keep the record itself alive while promotion can still use it as the
// current simulated task (to find the process of the task being started).
static bool kova_task_finish(struct kova_task *t) {
    struct kova_group *g = t->group;
    bool keep = t->kept;
    struct kova_task *pending = NULL;
    if (t->failed) {
        kova_word_lock_take(&g->lock);
        if (g->failed == NULL) {
            g->failed = t;
            keep = true;
            pending = kova_group_cancel_locked(g);
        }
        kova_word_lock_drop(&g->lock);
    }
    if (!keep) kova_task_drop_result(t);
    kova_group_done(g, 1 + kova_group_discard(pending), true);
    return !keep;
}

// A record whose result the group needs is listed immediately, in spawn order, regardless
// of when it starts. If all places are in use, enqueue without waiting for one.
KOVA_FN void kova_spawn(struct kova_group *g, struct kova_task *t, void (*run)(struct kova_task *), void (*drop)(struct kova_task *), void (*discard)(struct kova_task *), bool kept, const char *at) {
    *t = (struct kova_task){.run = run, .drop = drop, .discard = discard, .at = at, .group = g, .kept = kept};
    kova_word_lock_take(&g->lock);
    if (kept) {
        if (g->last != NULL) g->last->next = t;
        else g->first = t;
        g->last = t;
    }
    g->unfinished++;
    if (g->slots == SIZE_MAX) {
        kova_word_lock_drop(&g->lock);
        kova_task_start(g, t);
        return;
    }
    if (__atomic_load_n(&g->skip, __ATOMIC_ACQUIRE)) {
        kova_word_lock_drop(&g->lock);
        kova_group_done(g, kova_group_discard(t), false);
        return;
    }
    if (g->slots == 0) {
        if (g->tail != NULL) g->tail->queued = t;
        else g->pending = t;
        g->tail = t;
    } else {
        g->slots--;
        kova_task_start(g, t);
    }
    kova_word_lock_drop(&g->lock);
}

// Runs task `t` on this thread. Even discarding a skipped task can run program cleanup
// on a fresh thread. Keep `kova_task_now` through simulated admission in this turn.
__attribute__((unused)) static void kova_task_run(struct kova_task *t) {
    void *outer = kova_task_now;
#ifdef KOVA_TRACE
    // Only accessed through kova_task_now, which the scheduler saves with
    // this stack and which stays current through the task's final cleanup.
    struct kova_error_log log;
    log.last = 0;
    t->error_log = &log;
#endif
    kova_task_now = t;
    kova_stack_start();
    if (__atomic_load_n(&t->group->skip, __ATOMIC_ACQUIRE)) kova_task_discard(t);
    else t->run(t);
#ifdef KOVA_CHECKED_HEAP
    kova_heap_finish_begin();
#endif
    const bool release = t->world != NULL ? kova_sim_end(t) : kova_task_finish(t);
    kova_task_now = outer;
    if (release) free(t);
#ifdef KOVA_CHECKED_HEAP
    kova_heap_finish_end();
#endif
}

// Executable-only services may keep threads past the call that starts them. In a
// library, every service that needs a thread must instead use the export scope.
KOVA_FN int kova_program_thread_create(pthread_t *id, const pthread_attr_t *attr,
                                     void *(*run)(void *), void *job) {
#ifdef KOVA_LIBRARY
    (void)id; (void)attr; (void)run; (void)job;
    return ENOTSUP;
#else
    return pthread_create(id, attr, run, job);
#endif
}

#ifdef KOVA_LIBRARY
struct kova_thread {
    pthread_t id;
    struct kova_thread_scope *scope;
    void (*run)(void *);
    void *job;
    struct kova_thread *next;
};

struct kova_thread_scope {
    pthread_mutex_t lock;
    pthread_cond_t changed;
    size_t running;
    struct kova_thread *finished;
    // The host thread's usable CPUs, read by the host before its call's first thread starts,
    // or at the first ask: 0 until then.
    size_t cpu_count;
    // Whether a thread started in this call, from any of its threads (relaxed: only the
    // host's own store matters, as no other thread runs until the host starts one).
    bool started;
    struct kova_cpu_slots cpu;
};

// The host owns the outer scope. A worker inherits it before running Kova;
// reentry from C on either the host or a worker does not open a new scope.
// Each thread's scope is made once, by this initialiser, and reused by every call on the
// thread: its locks are never destroyed, as they hold nothing of the system's (a static
// lock isn't either), so an entry makes no system call and nothing outlives `dlclose`.
KOVA_STATE _Thread_local struct kova_thread_scope kova_export_scope = {
    .lock = PTHREAD_MUTEX_INITIALIZER, .changed = PTHREAD_COND_INITIALIZER,
    .cpu = {.lock = PTHREAD_MUTEX_INITIALIZER, .changed = PTHREAD_COND_INITIALIZER},
};
KOVA_STATE _Thread_local struct kova_thread_scope *kova_scope;
KOVA_STATE _Thread_local size_t kova_export_depth;
KOVA_STATE _Thread_local bool kova_thread_exiting;

KOVA_FN void kova_library_enter(void) {
    if (kova_export_depth++ != 0) return;
    struct kova_thread_scope *scope = &kova_export_scope;
    kova_scope = scope;
    scope->cpu_count = 0;
    scope->started = false;
    struct kova_cpu_slots *cpu = &scope->cpu;
    cpu->limit = 0;
    cpu->running = 1;
    cpu->ready = cpu->woken = (struct kova_cpu_queue){0};
    cpu->switch_at = 0;
    kova_cpu_slot = cpu;
}

static void kova_thread_join(struct kova_thread *t) {
    while (t != NULL) {
        if (pthread_join(t->id, NULL) != 0)
            kova_panic("can't join a library runtime thread", "the library thread scope");
        struct kova_thread *next = t->next;
        free(t);
        t = next;
    }
}

// Joins every thread the call started, as the call ends.
__attribute__((noinline)) static void kova_thread_scope_end(struct kova_thread_scope *scope) {
    const int saved = errno;
    kova_cpu_pause();
    pthread_mutex_lock(&scope->lock);
    while (scope->running != 0 || scope->finished != NULL) {
        if (scope->finished == NULL) {
            pthread_cond_wait(&scope->changed, &scope->lock);
            continue;
        }
        struct kova_thread *finished = scope->finished;
        scope->finished = NULL;
        pthread_mutex_unlock(&scope->lock);
        kova_thread_join(finished);
        pthread_mutex_lock(&scope->lock);
    }
    pthread_mutex_unlock(&scope->lock);
    errno = saved;
}

KOVA_FN void kova_library_leave(void) {
    --kova_export_depth;
    if (kova_export_depth != 0) {
        // A foreign TLS destructor can reenter after the worker closed its waiter.
        if (kova_thread_exiting && kova_export_depth == 1) {
            const int saved = errno;
            kova_waiter_close();
            errno = saved;
        }
        return;
    }
    struct kova_thread_scope *scope = kova_scope;
    // A call that started no thread has none to join, and no other thread touched its scope.
    if (__atomic_load_n(&scope->started, __ATOMIC_RELAXED)) kova_thread_scope_end(scope);
    kova_cpu_slot = NULL;
    kova_scope = NULL;
    if (kova_me.fd[0] >= 0) {
        const int saved = errno;
        kova_waiter_close();
        errno = saved;
    }
}

static void *kova_thread_main(void *thread) {
    struct kova_thread *t = thread;
    struct kova_thread_scope *scope = t->scope;
    kova_scope = scope;
    kova_export_depth = 1;
    t->run(t->job);
    kova_waiter_close();
    kova_thread_exiting = true;
    pthread_mutex_lock(&scope->lock);
    t->next = scope->finished;
    scope->finished = t;
    scope->running--;
    pthread_cond_signal(&scope->changed);
    pthread_mutex_unlock(&scope->lock);
    return NULL;
}

// Under scope->lock. Finishing a job isn't the same as exiting its thread:
// a foreign TLS destructor can reenter or wait for another job to start.
static void kova_thread_reap(struct kova_thread_scope *scope) {
    const pthread_t self = pthread_self();
    for (struct kova_thread **link = &scope->finished; *link != NULL;) {
        struct kova_thread *t = *link;
        const int e = pthread_equal(t->id, self) ? EBUSY : kova_sys_thread_try_join(t->id);
        if (e == EBUSY) {
            link = &t->next;
            continue;
        }
        if (e != 0) kova_panic("can't join a library runtime thread", "the library thread scope");
        *link = t->next;
        free(t);
    }
}

// Each job gets a joinable thread, never an idle cached one.
__attribute__((unused)) static void kova_thread_go(void (*run)(void *), void *job, const char *at) {
    struct kova_thread_scope *scope = kova_scope;
    if (scope == NULL) kova_panic("a library runtime thread needs an export call", at);
    struct kova_thread *t = kova_alloc(sizeof *t, at);
    *t = (struct kova_thread){.scope = scope, .run = run, .job = job};
    pthread_attr_t attr;
    kova_thread_attr(&attr, false, at);
    // Only the host starts a call's first thread: it reads its CPUs for the workers first.
    if (scope->cpu_count == 0) scope->cpu_count = kova_read_cpu_count(0);
    __atomic_store_n(&scope->started, true, __ATOMIC_RELAXED);
    pthread_mutex_lock(&scope->lock);
    // Don't retain every finished thread's stack until a long call returns.
    kova_thread_reap(scope);
    scope->running++;
    // Keep completion from publishing t before pthread_create sets its id.
    const int e = pthread_create(&t->id, &attr, kova_thread_main, t);
    pthread_mutex_unlock(&scope->lock);
    pthread_attr_destroy(&attr);
    if (e != 0) kova_panic("the system can't start another thread", at);
}
#else
// The threads that run one job each at a time, a task or a name's lookup: one whose job has
// ended waits, idle, for the next, so a thread is started only when none is idle, and ends
// only when `KOVA_THREADS_IDLE` others already wait. A thread that ends is torn down by the
// kernel after the job has said it ended, so the process may exit while one is still
// ending: then LeakSanitizer, which stops every thread at exit, can't read that one's
// registers and says so on stderr, a run under `--sanitize` that fails at random under load
// (joining it doesn't help: the join returns before the kernel is done). An idle thread is
// parked, which it stops in. So a program that never runs more than `KOVA_THREADS_IDLE` jobs
// at once never ends a thread; one that ran more, as a server after a burst of
// connections, keeps that many idle, each its stack's touched pages and a kernel thread.
#define KOVA_THREADS_IDLE 64

// ThreadSanitizer's options, under `--sanitize=thread`; `TSAN_OPTIONS` still overrides them.
// By default its exit sleeps 1 s (`atexit_sleep_ms`) while a thread besides the main one is
// alive, to see a race with a thread still at work as the process exits: in each test's
// process that has run a task. No thread of the runtime works on the program's memory past
// `main`'s return: every task ends within its `taskgroup` block, and once its group counts
// it ended (`kova_task_finish`) its thread touches only its own and, under their locks,
// `kova_threads` and the CPU scheduler. The threads left are parked (idle ones, the one
// signals arrive on), or finish a lookup or disk job whose caller left,
// which touches only its own storage and runtime state under its locks. A report that ends the program (as under
// `halt_on_error=1`) does so by `exit`, not Apple's default `abort()`, as AddressSanitizer's
// (`native_asan.h`, which says why it is visible). A library defines none: they are its host's,
// and its only global symbols are its exports.
#if __has_feature(thread_sanitizer)
const char *__tsan_default_options(void);
__attribute__((used, visibility("default"))) const char *__tsan_default_options(void) {
    return "atexit_sleep_ms=0:abort_on_error=0";
}
#endif
struct kova_thread {
    pthread_cond_t wake;
    // Its job, given by `kova_thread_go`; NULL while it has none.
    void (*run)(void *job);
    void *job;
    struct kova_thread *next;
};

KOVA_STATE struct {
    pthread_mutex_t lock;
    struct kova_thread *idle;
    size_t idle_count;
} kova_threads = {PTHREAD_MUTEX_INITIALIZER, NULL, 0};

static void *kova_thread_main(void *thread) {
    struct kova_thread *me = thread;
    pthread_mutex_lock(&kova_threads.lock);
    for (;;) {
        while (me->run == NULL) pthread_cond_wait(&me->wake, &kova_threads.lock);
        void (*run)(void *) = me->run;
        me->run = NULL;
        pthread_mutex_unlock(&kova_threads.lock);
        run(me->job);
        // The next job finds the thread as a new one: each job puts back what it changes
        // of the thread's own, but its waiter, made at its first wait, its last caller and
        // the world it made last.
        kova_waiter_close();
        kova_caller = "(unknown)";
        kova_sim_held = NULL;
        pthread_mutex_lock(&kova_threads.lock);
        if (kova_threads.idle_count == KOVA_THREADS_IDLE) break;
        me->next = kova_threads.idle;
        kova_threads.idle = me;
        kova_threads.idle_count++;
    }
    pthread_mutex_unlock(&kova_threads.lock);
    pthread_cond_destroy(&me->wake);
    free(me);
    return NULL;
}

// Runs `run(job)` on a thread of its own: an idle one, else a new one.
__attribute__((unused)) static void kova_thread_go(void (*run)(void *), void *job, const char *at) {
    pthread_mutex_lock(&kova_threads.lock);
    struct kova_thread *t = kova_threads.idle;
    if (t != NULL) {
        kova_threads.idle = t->next;
        kova_threads.idle_count--;
        t->run = run;
        t->job = job;
        pthread_cond_signal(&t->wake);
        pthread_mutex_unlock(&kova_threads.lock);
        return;
    }
    pthread_mutex_unlock(&kova_threads.lock);
#ifdef KOVA_CHECKED_HEAP
    t = kova_alloc(sizeof *t, kova_heap_thread_site);
#else
    t = kova_alloc(sizeof *t, at);
#endif
    *t = (struct kova_thread){.run = run, .job = job};
    pthread_cond_init(&t->wake, NULL);
    pthread_attr_t attr;
    kova_thread_attr(&attr, true, at);
    pthread_t id;
    const int e = pthread_create(&id, &attr, kova_thread_main, t);
    pthread_attr_destroy(&attr);
    if (e != 0) kova_panic("the system can't start another thread", at);
}

#endif

static void kova_task_job(void *job) {
    kova_task_run(job);
}

// Run a simulated task in its world's turns, an epoll group's task on its worker,
// or a real task on a dedicated thread otherwise.
KOVA_RT void kova_os_task_thread(void *job, const char *at) {
    if (((struct kova_task *)job)->world != NULL) {
        kova_sim_start(job, at);
        return;
    }
#ifdef KOVA_INTERNAL_IO_EPOLL
    if (((struct kova_task *)job)->group->io_worker != NULL) {
        kova_io_enqueue(job, at);
        return;
    }
#endif
    kova_thread_go(kova_task_job, job, at);
}

static size_t kova_read_cpu_count(pid_t tid) {
    const size_t n = kova_sys_affinity_count(tid);
    if (n != 0) return n;
    const int saved = errno;
    const long online = sysconf(_SC_NPROCESSORS_ONLN);
    errno = saved;
    return online > 0 ? (size_t)online : 1;
}

#ifndef KOVA_LIBRARY
KOVA_STATE pthread_once_t kova_cpu_count_once = PTHREAD_ONCE_INIT;
KOVA_STATE size_t kova_cpu_count;

static void kova_cpu_count_init(void) {
    kova_cpu_count = kova_read_cpu_count(0);
}
#endif

// Both the CPU scheduler and std::Cpu use the same snapshot. In a library it is the host
// thread's mask: a worker finds it read, as the host reads it before starting the call's
// first thread (`kova_thread_go`), so only the host writes it, while it runs alone.
KOVA_FN size_t kova_usable_cpus(void) {
#ifdef KOVA_LIBRARY
    struct kova_thread_scope *scope = kova_scope;
    if (scope->cpu_count == 0) scope->cpu_count = kova_read_cpu_count(0);
    return scope->cpu_count;
#else
    pthread_once(&kova_cpu_count_once, kova_cpu_count_init);
    return kova_cpu_count;
#endif
}

KOVA_RT size_t kova_os_cpu_parallelism(void *world, const char *at) {
    if (world != NULL) return kova_sim_mine(world, at)->cpu_parallelism;
    return kova_usable_cpus();
}

static struct kova_cpu_slots *kova_cpu_current(void) {
#ifdef KOVA_LIBRARY
    return kova_scope != NULL ? &kova_scope->cpu : NULL;
#else
    return &kova_program_cpu;
#endif
}

#define KOVA_CPU_QUANTUM_NS UINT64_C(1000000)

static void kova_cpu_arm(struct kova_cpu_slots *cpu, uint64_t now) {
    __atomic_store_n(&cpu->switch_at, now + KOVA_CPU_QUANTUM_NS, __ATOMIC_RELAXED);
}

static void kova_cpu_push(struct kova_cpu_slots *cpu, struct kova_cpu_queue *q, struct kova_cpu_ready *r) {
    r->queued_at = kova_mono();
    if (cpu->ready.first == NULL && cpu->woken.first == NULL) kova_cpu_arm(cpu, r->queued_at);
    r->next = NULL;
    if (q->last != NULL) q->last->next = r;
    else q->first = r;
    q->last = r;
}

// With a group, skip both other groups and suspended stacks: helping must not make
// the joiner's stack wait for work that depends on that join returning.
static struct kova_cpu_ready *kova_cpu_take(struct kova_cpu_slots *cpu, struct kova_group *g) {
    struct kova_cpu_queue *q = &cpu->ready;
    // Woken stacks go first unless the oldest unstarted task has waited more
    // than a quantum longer. Comparing queue timestamps needs no clock read.
    if (g == NULL && cpu->woken.first != NULL) {
        const struct kova_cpu_ready *ready = q->first;
        const uint64_t wake_at = cpu->woken.first->queued_at;
        if (ready == NULL || wake_at <= ready->queued_at || wake_at - ready->queued_at <= KOVA_CPU_QUANTUM_NS)
            q = &cpu->woken;
    }
    struct kova_cpu_ready *prev = NULL;
    struct kova_cpu_ready *r = q->first;
    while (r != NULL && g != NULL && r->task->group != g) {
        prev = r;
        r = r->next;
    }
    if (r != NULL) {
        if (prev != NULL) prev->next = r->next;
        else q->first = r->next;
        if (q->last == r) q->last = prev;
        if (cpu->ready.first == NULL && cpu->woken.first == NULL)
            __atomic_store_n(&cpu->switch_at, 0, __ATOMIC_RELAXED);
    }
    return r;
}

static void kova_cpu_worker(void *job);

// Transfer the caller's slot under the scheduler lock.
// Return an unstarted task with its slot reserved, to dispatch or
// run on this stack after unlocking.
static struct kova_task *kova_cpu_handoff(struct kova_cpu_slots *cpu) {
    struct kova_cpu_ready *r = kova_cpu_take(cpu, NULL);
    if (r == NULL) cpu->running--;
    else if (r->task == NULL) {
        ((struct kova_cpu_wake *)r)->granted = true;
        pthread_cond_broadcast(&cpu->changed);
    } else return r->task;
    return NULL;
}

static void kova_cpu_worker(void *job) {
    struct kova_cpu_slots *cpu = kova_cpu_current();
    kova_cpu_slot = cpu;
    struct kova_task *t = job;
    do {
        kova_task_run(t);
        pthread_mutex_lock(&cpu->lock);
        t = kova_cpu_handoff(cpu);
        pthread_mutex_unlock(&cpu->lock);
    } while (t != NULL);
    kova_cpu_slot = NULL;
}

// `os::task_pool(job)`: queue a CPU task and borrow a thread only for an available slot.
KOVA_RT void kova_os_task_pool(void *job, const char *at) {
    struct kova_cpu_slots *cpu = kova_cpu_current();
    if (cpu == NULL) kova_panic("a library CPU task needs an export call", at);
    struct kova_task *t = job;
    pthread_mutex_lock(&cpu->lock);
    if (cpu->limit == 0) cpu->limit = kova_usable_cpus();
    const bool available = cpu->running < cpu->limit;
    if (available) cpu->running++;
    else {
        t->cpu_ready.task = t;
        kova_cpu_push(cpu, &cpu->ready, &t->cpu_ready);
    }
    pthread_mutex_unlock(&cpu->lock);
    if (!available) return;
#ifdef KOVA_INTERNAL_IO_EPOLL
    if (kova_io_defer_cpu_start(t)) return;
#endif
    kova_thread_go(kova_cpu_worker, t, t->at);
}

KOVA_FN struct kova_cpu_slots *kova_cpu_pause(void) {
    struct kova_cpu_slots *cpu = kova_cpu_slot;
    if (cpu == NULL) return NULL;
    const int saved = errno;
    kova_cpu_slot = NULL;
    pthread_mutex_lock(&cpu->lock);
    struct kova_task *t = kova_cpu_handoff(cpu);
    pthread_mutex_unlock(&cpu->lock);
    if (t != NULL) kova_thread_go(kova_cpu_worker, t, t->at);
    errno = saved;
    return cpu;
}

// A suspended stack remains on its original thread. The node lives until a handoff
// takes it from the queue and grants the slot under the same lock as the condvar.
static void kova_cpu_await(struct kova_cpu_slots *cpu, struct kova_cpu_wake *w) {
    while (!w->granted) pthread_cond_wait(&cpu->changed, &cpu->lock);
}

KOVA_FN void kova_cpu_resume(struct kova_cpu_slots *cpu) {
    if (cpu == NULL) return;
    const int saved = errno;
    pthread_mutex_lock(&cpu->lock);
    if (cpu->limit == 0 || cpu->running < cpu->limit) cpu->running++;
    else {
        struct kova_cpu_wake w = {0};
        kova_cpu_push(cpu, &cpu->woken, &w.ready);
        kova_cpu_await(cpu, &w);
    }
    pthread_mutex_unlock(&cpu->lock);
    kova_cpu_slot = cpu;
    errno = saved;
}

// Keep the handoff frame off the common switch point with no queued work.
__attribute__((noinline)) static void kova_cpu_switch_due(struct kova_cpu_slots *cpu, uint64_t at) {
    if (kova_mono() < at) return;
    const int saved = errno;
    pthread_mutex_lock(&cpu->lock);
    // Recheck under the lock: only one contender yields per quantum, and only
    // to existing work. Hand off before requeuing this stack so it cannot
    // pick itself. The yielded stack joins the same queue as waking stacks.
    if (__atomic_load_n(&cpu->switch_at, __ATOMIC_RELAXED) == at) {
        struct kova_task *t = kova_cpu_handoff(cpu);
        struct kova_cpu_wake w = {0};
        kova_cpu_push(cpu, &cpu->woken, &w.ready);
        kova_cpu_arm(cpu, w.ready.queued_at);
        if (t != NULL) {
            pthread_mutex_unlock(&cpu->lock);
            kova_thread_go(kova_cpu_worker, t, t->at);
            pthread_mutex_lock(&cpu->lock);
        }
        kova_cpu_await(cpu, &w);
    }
    pthread_mutex_unlock(&cpu->lock);
    errno = saved;
}

KOVA_FN void kova_cpu_switch(void) {
    struct kova_cpu_slots *cpu = kova_cpu_slot;
    if (cpu == NULL) return;
    const uint64_t at = __atomic_load_n(&cpu->switch_at, __ATOMIC_RELAXED);
    if (at != 0) kova_cpu_switch_due(cpu, at);
}

// Whether a join may run a task on its own stack: a task counts on `KOVA_STACK_SIZE`, so all
// but 1 MiB of that must be left. Deeper, or on a smaller stack, the join parks, which gives its
// slot to a thread for the task. Each join in a tree of groups that divide their work takes a
// few hundred bytes to a few KiB, so those help all the way down.
static bool kova_cpu_has_room(void) {
#if __has_feature(thread_sanitizer)
    if (kova_call_depth > KOVA_CALL_DEPTH_MAX / 8) return false;
#endif
    return kova_stack_left((uintptr_t)__builtin_frame_address(0)) >= KOVA_STACK_SIZE - ((size_t)1 << 20);
}

static struct kova_task *kova_cpu_help(struct kova_cpu_slots *cpu, struct kova_group *g) {
    if (cpu == NULL || !kova_cpu_has_room()) return NULL;
    pthread_mutex_lock(&cpu->lock);
    struct kova_cpu_ready *r = kova_cpu_slot != NULL || cpu->running < cpu->limit ? kova_cpu_take(cpu, g) : NULL;
    if (r != NULL && kova_cpu_slot == NULL) {
        cpu->running++;
        kova_cpu_slot = cpu;
    }
    pthread_mutex_unlock(&cpu->lock);
    return r != NULL ? r->task : NULL;
}

// At join, help only this group's tasks, not arbitrary work that might depend on
// the join returning. If there's nothing to help with, or no room for it on this stack, the
// park releases the slot: a queued task waits only while others hold every slot, so it starts
// as one of them ends or parks.
KOVA_FN void kova_group_wait(struct kova_group *g) {
    if (g->world != NULL) {
        kova_sim_group_wait(g);
        return;
    }
    kova_cpu_switch();
    struct kova_cpu_slots *cpu = g->cpu ? kova_cpu_current() : NULL;
#ifdef KOVA_INTERNAL_IO_EPOLL
    // The I/O dispatcher must remain free to run its other fibers.
    if (kova_io_group != NULL) cpu = NULL;
#endif
    const bool held = kova_cpu_slot != NULL;
    kova_word_lock_take(&g->lock);
    while (g->unfinished > 0) {
        // Check for a job under the same lock as the park decision, so a
        // concurrent promotion cannot go unnoticed.
        struct kova_task *t = kova_cpu_help(cpu, g);
        if (t != NULL) {
            kova_word_lock_drop(&g->lock);
            kova_task_run(t);
            if (!held) kova_cpu_pause();
            kova_word_lock_take(&g->lock);
            continue;
        }
        kova_park_notified(&g->lock, &g->parked, NULL, "a block's wait");
    }
    kova_word_lock_drop(&g->lock);
}

// The group's end: waits for every task, then drops each result its block's `}` didn't
// write, and frees the records it kept, the first to fail's too.
KOVA_FN void kova_group_end(struct kova_group *g) {
    kova_group_wait(g);
    if (g->failed != NULL && !g->failed->kept) kova_task_free(g->failed);
    struct kova_task *t = g->first;
    while (t != NULL) {
        struct kova_task *next = t->next;
        kova_task_free(t);
        t = next;
    }
    if (g->sim_started) kova_sim_group_end(g->world);
#ifdef KOVA_INTERNAL_IO_EPOLL
    kova_io_end(g);
#endif
}
