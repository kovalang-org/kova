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
    // The same for an owner that gave up a CPU slot to wait: the scheduler wakes it, with a slot.
    struct kova_cpu_wake *joiner;
    // Tasks not yet finished, including pending tasks and their cleanup on cancellation.
    size_t unfinished;
    // Free slots, or SIZE_MAX for an uncapped group; pending tasks have not yet been
    // submitted to the scheduler. Their queue is separate from the order of results.
    size_t slots;
    struct kova_task *pending;
    struct kova_task *tail;
    // Its tasks that wait for a CPU slot, oldest first. Under the scheduler's lock.
    struct kova_task *ready;
    struct kova_task *ready_tail;
#if !defined(KOVA_SYS_THREAD_NEVER_SLEEPS) && !defined(KOVA_CPU_FIBERS)
    // The last task a `spawn` or a promotion gave a thread, until it has ended, and that thread
    // if it was idle: the join may take the task back (`kova_cpu_take_back`). Written by the one that
    // starts the task, with `lock` under a `limit` and else by the spawner, which is the joiner;
    // `given` is cleared under `lock` by the task's end.
    struct kova_task *given;
    struct kova_thread *given_to;
#elif defined(KOVA_CPU_FIBERS)
    size_t starts; // Initial parallel starts made by the spawner, under the scheduler lock.
#endif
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
#ifdef KOVA_TASKS_SUSPEND
    // The transport's worker on which this group was opened; NULL for one whose tasks have
    // threads. The outermost group may dispatch children elsewhere; its body and result
    // writes stay here.
    struct kova_io_worker *io_worker;
#endif
};

// Tasks on a simulated world, at the end.
static void kova_sim_start(struct kova_task *t, const char *at);
static bool kova_sim_end(struct kova_task *t);
static void kova_sim_group_wait(struct kova_group *g);
static void kova_sim_group_end(struct kova_world *w);
static void kova_sim_wake(struct kova_turn *t);

struct kova_cpu_queue {
    struct kova_cpu_ready *first, *last;
};

// A suspended stack's queue entry. A stack tied to a thread also needs
// a baton so handing it a slot wakes just that thread.
struct kova_cpu_wake {
    struct kova_cpu_ready ready;
    struct kova_baton granted;
#ifdef KOVA_CPU_FIBERS
    struct kova_cpu_stack *stack; // NULL when the thread itself must resume.
    uint64_t queued;
#endif
};

// Slots belong to the scheduler, not the thread supply. `running` includes handoffs
// to threads that haven't reached their job yet. No path under this lock takes a group
// or wait-source lock; a spawn or promotion can submit with its group locked.
//
// A free slot goes to a stack that waits for it, and starts a task only when none does, but
// for the turn an unstarted task gets so that it can't starve (`kova_cpu_start_due`). With the
// joins' part (`kova_group_wait`) that bounds a tree's stacks by the slots times its depth.
struct kova_cpu_slots {
    struct kova_word_lock lock;
    size_t limit, running;
    // Unstarted tasks, and suspended stacks that can go on, each oldest first.
    struct kova_cpu_queue ready, woken;
    size_t woken_count;
    // The turns unstarted tasks have had before woken stacks (`kova_cpu_start_due`): how many, the
    // last one's number until its task ends (then 0), when its quantum is used up, and since
    // when woken stacks have been preferred again (0 for not yet).
    uint64_t turns, turn, turn_end, passed_at;
    // When a running stack gives its turn, once a switch point has read the clock for it:
    // `KOVA_CPU_UNTIMED` until then, so queueing doesn't. Zero means no demand. The
    // switch-point fast path only reads this, without locking.
    uint64_t switch_at;
#ifdef KOVA_CPU_FIBERS
    struct kova_cpu_ready *main; // Needs no slot.
    // One FIFO for starts and resumes. A computation that never parks
    // cannot take the last place for I/O, or the converse.
    struct kova_cpu_queue io;
    size_t io_limit, io_running;
    bool prefer_io, looking;
    uint32_t nap;
    uint64_t pushes;
#endif
};

#ifndef KOVA_LIBRARY
#ifdef KOVA_CPU_FIBERS
// Keep the lock and both ends of the ready queue on one cache line.
_Alignas(64)
#endif
KOVA_STATE struct kova_cpu_slots kova_program_cpu = {.lock = KOVA_WORD_LOCK_INIT};
#define kova_cpu_slot (kova_state_here()->cpu_slot)
#define kova_foreign_cpu (kova_state_here()->foreign_cpu)
#else
// In a shared library each separate TLS address can cost a resolver call.
#define kova_cpu_slot kova_library.slot
#define kova_foreign_cpu kova_library.foreign
#endif

// The group on a capability: its `self`, its table's `start`, and its `world()`.
KOVA_FN void kova_group_open(struct kova_group *g, void *self, void (*start)(void *, void *), void *world, bool io_capable) {
#ifdef KOVA_TASKS_SUSPEND
    g->io_worker = NULL;
#endif
    g->self = self;
    g->start = start;
    g->lock = (struct kova_word_lock)KOVA_WORD_LOCK_INIT;
    g->parked = NULL;
    g->joiner = NULL;
    g->unfinished = 0;
    g->slots = SIZE_MAX;
    g->pending = NULL;
    g->tail = NULL;
    g->ready = NULL;
    g->ready_tail = NULL;
#if !defined(KOVA_SYS_THREAD_NEVER_SLEEPS) && !defined(KOVA_CPU_FIBERS)
    g->given = NULL;
    g->given_to = NULL;
#elif defined(KOVA_CPU_FIBERS)
    g->starts = 0;
#endif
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

static void kova_cpu_wake_joiner(struct kova_group *g);

// Once a record is counted as finished, no cleanup of its arguments can outlive the
// group. Reuse the place of `admitted`, a task that had one, for the oldest pending record, if
// any. Dispatch under the lock so starts cannot overtake each other or race detachment on cancellation.
static void kova_group_done(struct kova_group *g, size_t n, struct kova_task *admitted) {
    kova_word_lock_take(&g->lock);
#if !defined(KOVA_SYS_THREAD_NEVER_SLEEPS) && !defined(KOVA_CPU_FIBERS)
    // From here its thread may have another job.
    if (admitted != NULL && __atomic_load_n(&g->given, __ATOMIC_RELAXED) == admitted) __atomic_store_n(&g->given, NULL, __ATOMIC_RELAXED);
#endif
    bool promoted = false;
    if (admitted != NULL && g->slots != SIZE_MAX) {
        struct kova_task *next = g->pending;
        if (next != NULL) {
            g->pending = next->queued;
            if (g->pending == NULL) g->tail = NULL;
            next->queued = NULL;
            kova_task_start(g, next);
            promoted = true;
        } else g->slots++;
    }
    g->unfinished -= n;
    if (g->unfinished == 0 && g->waiter != NULL) kova_sim_wake(g->waiter);
    if (g->unfinished == 0 && g->parked != NULL) kova_notify(g->parked);
    // A joiner waits only for tasks that have started, so a promoted one, queued, wakes it.
    if ((g->unfinished == 0 || promoted) && g->joiner != NULL) kova_cpu_wake_joiner(g);
    kova_word_lock_drop(&g->lock);
}

KOVA_RT void kova_group_cancel(struct kova_group *g) {
    kova_word_lock_take(&g->lock);
    struct kova_task *pending = kova_group_cancel_locked(g);
    kova_word_lock_drop(&g->lock);
    if (pending != NULL) kova_group_done(g, kova_group_discard(pending), NULL);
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
    kova_group_done(g, 1 + kova_group_discard(pending), t);
    return !keep;
}

#ifdef KOVA_CPU_FIBERS
static void kova_cpu_main_here(void);
#endif

// A record whose result the group needs is listed immediately, in spawn order, regardless
// of when it starts. If all places are in use, enqueue without waiting for one.
KOVA_FN void kova_spawn(struct kova_group *g, struct kova_task *t, void (*run)(struct kova_task *), void (*drop)(struct kova_task *), void (*discard)(struct kova_task *), bool kept, const char *at) {
#ifdef KOVA_CPU_FIBERS
    // Only the root can spawn outside a task. Keep even its untimed waits
    // on the original thread until the program actually starts a task.
    if (kova_cpu_on == NULL && kova_task_now == NULL) kova_cpu_main_here();
#endif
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
        kova_group_done(g, kova_group_discard(t), NULL);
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

#ifdef KOVA_LIBRARY
struct kova_thread {
    struct kova_sys_thread id;
    struct kova_thread_scope *scope;
    void (*run)(void *);
    void *job;
    struct kova_thread *next;
};

struct kova_thread_scope {
    struct kova_word_lock lock;
    // Given as each job ends, for the host as it waits for them all.
    struct kova_baton ended;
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
// Resolve one TLS address for the whole call state, including in a dynamically loaded library.
KOVA_STATE _Thread_local struct {
    struct kova_thread_scope host;
    struct kova_cpu_slots *slot, *foreign;
    struct kova_thread_scope *scope;
    size_t depth;
    bool exiting;
} kova_library = {
    .host = {.lock = KOVA_WORD_LOCK_INIT, .cpu = {.lock = KOVA_WORD_LOCK_INIT}},
};

KOVA_FN void kova_library_enter(void) {
    if (kova_library.depth++ != 0) return;
    struct kova_thread_scope *scope = &kova_library.host;
    kova_library.scope = scope;
    scope->cpu_count = 0;
    scope->started = false;
    struct kova_cpu_slots *cpu = &scope->cpu;
    cpu->limit = 0;
    cpu->running = 1;
    cpu->ready = cpu->woken = (struct kova_cpu_queue){0};
    cpu->woken_count = 0;
    cpu->turn = cpu->turn_end = cpu->passed_at = 0;
    cpu->switch_at = 0;
    kova_cpu_slot = cpu;
}

static void kova_thread_join(struct kova_thread *t) {
    while (t != NULL) {
        if (kova_sys_thread_join(&t->id) != 0)
            kova_panic("can't join a library runtime thread", "the library thread scope");
        struct kova_thread *next = t->next;
        free(t);
        t = next;
    }
}

// Joins every thread the call started, as the call ends.
__attribute__((noinline)) static void kova_thread_scope_end(struct kova_thread_scope *scope) {
    const struct kova_sys_c_error saved = kova_sys_c_error();
    kova_cpu_pause();
    kova_word_lock_take(&scope->lock);
    while (scope->running != 0 || scope->finished != NULL) {
        if (scope->finished == NULL) {
            // A job that ends once the lock is free gives the baton after it is listed.
            kova_word_lock_drop(&scope->lock);
            kova_baton_take(&scope->ended);
            kova_word_lock_take(&scope->lock);
            continue;
        }
        struct kova_thread *finished = scope->finished;
        scope->finished = NULL;
        kova_word_lock_drop(&scope->lock);
        kova_thread_join(finished);
        kova_word_lock_take(&scope->lock);
    }
    kova_word_lock_drop(&scope->lock);
    kova_sys_c_error_restore(saved);
}

KOVA_FN void kova_library_leave(void) {
    --kova_library.depth;
    if (kova_library.depth != 0) {
        // A foreign TLS destructor can reenter after the worker closed its waiter.
        if (kova_library.exiting && kova_library.depth == 1) kova_waiter_close();
        return;
    }
    struct kova_thread_scope *scope = kova_library.scope;
    // A call that started no thread has none to join, and no other thread touched its scope.
    if (__atomic_load_n(&scope->started, __ATOMIC_RELAXED)) kova_thread_scope_end(scope);
    kova_cpu_slot = NULL;
    kova_library.scope = NULL;
    kova_waiter_close();
}

static void *kova_thread_main(void *thread) {
    struct kova_thread *t = thread;
    struct kova_thread_scope *scope = t->scope;
    kova_library.scope = scope;
    kova_library.depth = 1;
    t->run(t->job);
    kova_waiter_close();
    kova_library.exiting = true;
    kova_word_lock_take(&scope->lock);
    t->next = scope->finished;
    scope->finished = t;
    scope->running--;
    kova_word_lock_drop(&scope->lock);
    // The scope is still there: the host leaves it only once it has joined this thread.
    kova_baton_give(&scope->ended);
    return NULL;
}

// Under scope->lock. Finishing a job isn't the same as exiting its thread:
// a foreign TLS destructor can reenter, on a thread listed here too, or wait for another job to
// start. A thread that hasn't ended, the caller among them, stays for the call's end to join.
static void kova_thread_reap(struct kova_thread_scope *scope) {
    for (struct kova_thread **link = &scope->finished; *link != NULL;) {
        struct kova_thread *t = *link;
        if (!kova_sys_thread_try_join(&t->id)) {
            link = &t->next;
            continue;
        }
        *link = t->next;
        free(t);
    }
}

// Each job gets a joinable thread, never an idle cached one: gives NULL.
__attribute__((unused)) static struct kova_thread *kova_thread_go(void (*run)(void *), void *job, const char *at) {
    struct kova_thread_scope *scope = kova_library.scope;
    if (scope == NULL) kova_panic("a library runtime thread needs an export call", at);
    struct kova_thread *t = kova_alloc(sizeof *t, at);
    *t = (struct kova_thread){.scope = scope, .run = run, .job = job};
    // Only the host starts a call's first thread: it reads its CPUs for the workers first.
    if (scope->cpu_count == 0) scope->cpu_count = kova_sys_cpus();
    __atomic_store_n(&scope->started, true, __ATOMIC_RELAXED);
    kova_word_lock_take(&scope->lock);
    // Don't retain every finished thread's stack until a long call returns.
    kova_thread_reap(scope);
    scope->running++;
    // Keep completion from publishing t before the start sets its id.
    const kova_sys_error e = kova_sys_thread_launch(&t->id, KOVA_STACK_SIZE, kova_thread_main, t);
    kova_word_lock_drop(&scope->lock);
    if (e != 0) kova_panic("the system can't start another thread", at);
    return NULL;
}

static bool kova_thread_take_back(struct kova_thread *t) {
    (void)t;
    return false;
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
    // Given once an idle thread has its next job.
    struct kova_baton wake;
    // Its job, which `kova_thread_go` sets.
    void (*run)(void *job);
    void *job;
    struct kova_thread *next;
};

KOVA_STATE struct {
    struct kova_word_lock lock;
    struct kova_thread *idle;
    size_t idle_count;
} kova_threads = {KOVA_WORD_LOCK_INIT, NULL, 0};

// While an idle thread wakes for a job the pool may fill again. In that case leave it the
// job: the thread can retire when it finishes, but not while it sleeps on its baton.
static bool kova_thread_idle(struct kova_thread *t, bool reclaim) {
    kova_word_lock_take(&kova_threads.lock);
    const bool idle = kova_threads.idle_count < KOVA_THREADS_IDLE && (!reclaim || kova_baton_take_back(&t->wake));
    if (idle) {
        t->next = kova_threads.idle;
        kova_threads.idle = t;
        kova_threads.idle_count++;
    }
    kova_word_lock_drop(&kova_threads.lock);
    return idle;
}

static void kova_thread_loop(struct kova_thread *me) {
    for (;;) {
        me->run(me->job);
        // The next job finds the thread as a new one: each job puts back what it changes
        // of the thread's own, but its waiter, made at its first wait, its last caller and
        // the world it made last.
        kova_waiter_close();
        kova_caller = "(unknown)";
        kova_sim_held = NULL;
        if (!kova_thread_idle(me, false)) break;
        kova_baton_take_kept(&me->wake);
    }
}

static void *kova_thread_main(void *thread) {
    kova_thread_loop(thread);
    free(thread);
    return NULL;
}

// Runs `run(job)` on a thread of its own: an idle one, which it gives, else a new one (NULL).
__attribute__((unused)) static struct kova_thread *kova_thread_go(void (*run)(void *), void *job, const char *at) {
    kova_word_lock_take(&kova_threads.lock);
    struct kova_thread *t = kova_threads.idle;
    if (t != NULL) {
        kova_threads.idle = t->next;
        kova_threads.idle_count--;
    }
    kova_word_lock_drop(&kova_threads.lock);
    if (t != NULL) {
        // Off the list, it is this thread's alone until it has the job.
        t->run = run;
        t->job = job;
        kova_baton_give(&t->wake);
        return t;
    }
#ifdef KOVA_CHECKED_HEAP
    t = kova_alloc(sizeof *t, kova_heap_thread_site);
#else
    t = kova_alloc(sizeof *t, at);
#endif
    *t = (struct kova_thread){.run = run, .job = job};
    // Bounded admission serializes starts. The job runs before taking the group lock.
    if (kova_sys_thread_launch(NULL, KOVA_STACK_SIZE, kova_thread_main, t) != 0)
        kova_panic("the system can't start another thread", at);
    return NULL;
}

// Takes back the job `kova_thread_go` gave idle thread `t`, which is idle again and never knows:
// false once the thread has it. The caller knows that the job hasn't ended, or `t` may be gone.
// It lists the thread itself: a thread still waking would be missed by the next job, which
// would start another.
KOVA_FN bool kova_thread_take_back(struct kova_thread *t) {
    return kova_thread_idle(t, true);
}

#endif

static void kova_task_job(void *job) {
    kova_task_run(job);
}

// Run a simulated task in its world's turns, a task that suspends on its group's worker,
// or a real task on a dedicated thread otherwise.
KOVA_RT void kova_os_task_thread(void *job, const char *at) {
    if (((struct kova_task *)job)->world != NULL) {
        kova_sim_start(job, at);
        return;
    }
#ifdef KOVA_TASKS_SUSPEND
    if (((struct kova_task *)job)->group->io_worker != NULL) {
        kova_io_enqueue(job, at);
        return;
    }
#endif
    kova_thread_go(kova_task_job, job, at);
}

#ifndef KOVA_LIBRARY
// 0 until the first ask.
KOVA_STATE size_t kova_cpu_count;
#endif

// Both the CPU scheduler and std::Cpu use the same snapshot. In a library it is the host
// thread's mask: a worker finds it read, as the host reads it before starting the call's
// first thread (`kova_thread_go`), so only the host writes it, while it runs alone.
KOVA_FN size_t kova_usable_cpus(void) {
#ifdef KOVA_LIBRARY
    struct kova_thread_scope *scope = kova_library.scope;
    if (scope->cpu_count == 0) scope->cpu_count = kova_sys_cpus();
    return scope->cpu_count;
#else
    // Threads that ask first at once each read it, and all take the count one of them stores.
    // Relaxed: it says nothing of other memory.
    size_t n = __atomic_load_n(&kova_cpu_count, __ATOMIC_RELAXED);
    if (n != 0) return n;
    const size_t mine = kova_sys_cpus();
    return __atomic_compare_exchange_n(&kova_cpu_count, &n, mine, false, __ATOMIC_RELAXED, __ATOMIC_RELAXED) ? mine : n;
#endif
}

KOVA_RT size_t kova_os_cpu_parallelism(void *world, const char *at) {
    if (world != NULL) return kova_sim_mine(world, at)->cpu_parallelism;
    return kova_usable_cpus();
}

static struct kova_cpu_slots *kova_cpu_current(void) {
#ifdef KOVA_LIBRARY
    return kova_library.scope != NULL ? &kova_library.scope->cpu : NULL;
#else
    return &kova_program_cpu;
#endif
}

#define KOVA_CPU_QUANTUM_NS UINT64_C(1000000)
#define KOVA_CPU_UNTIMED UINT64_C(1)

#ifdef KOVA_CPU_FIBERS
// Waking stacks that fit in free slots have a looker. They don't need a
// running task to yield, or to read the clock on every switch point.
// An unstarted task always arms the timer and keeps its deadline.
static void kova_cpu_demand(struct kova_cpu_slots *cpu, bool start) {
    if ((start || cpu->running + cpu->woken_count >= cpu->limit) &&
        __atomic_load_n(&cpu->switch_at, __ATOMIC_RELAXED) == 0)
        __atomic_store_n(&cpu->switch_at, KOVA_CPU_UNTIMED, __ATOMIC_RELAXED);
}
#endif

static void kova_cpu_push(struct kova_cpu_slots *cpu, struct kova_cpu_queue *q, struct kova_cpu_ready *r) {
#ifdef KOVA_CPU_FIBERS
    kova_cpu_demand(cpu, r->task != NULL);
#else
    if (cpu->ready.first == NULL && cpu->woken.first == NULL)
        __atomic_store_n(&cpu->switch_at, KOVA_CPU_UNTIMED, __ATOMIC_RELAXED);
#endif
    r->next = NULL;
    r->prev = q->last;
#ifdef KOVA_CPU_FIBERS
    cpu->pushes++;
    if (r->task == NULL) ((struct kova_cpu_wake *)r)->queued = cpu->pushes;
#endif
    if (q->last != NULL) q->last->next = r;
    else q->first = r;
    q->last = r;
    struct kova_task *t = r->task;
    if (t == NULL) {
        cpu->woken_count++;
        return;
    }
    struct kova_group *g = t->group;
    t->queued = NULL;
    if (g->ready_tail != NULL) g->ready_tail->queued = t;
    else g->ready = t;
    g->ready_tail = t;
}

// Whether the oldest unstarted task goes before the woken stacks. What such a turn costs is the
// stack it adds, so the next comes once the woken have been preferred for as long as it takes to
// give each of them a quantum: neither queue starves, and where tasks run for long, the more
// stacks wait the slower new ones come. A turn whose task has ended added none: the rest of its
// quantum goes to the next task, and then the woken are preferred for one quantum only. So short
// tasks don't wait for long ones.
static bool kova_cpu_start_due(struct kova_cpu_slots *cpu, struct kova_cpu_ready *r) {
    const uint64_t now = kova_sys_monotonic();
    if (cpu->turn != 0 || now >= cpu->turn_end) {
        if (cpu->passed_at == 0) cpu->passed_at = now;
        const uint64_t quanta = 1 + (cpu->turn != 0 ? cpu->woken_count / cpu->limit : 0);
        if (now - cpu->passed_at < quanta * KOVA_CPU_QUANTUM_NS) return false;
        cpu->passed_at = 0;
        cpu->turn_end = now + KOVA_CPU_QUANTUM_NS;
    }
    cpu->turn = r->turn = ++cpu->turns;
    return true;
}

// The next to have a slot. With a group, an unstarted task of that group alone: helping must
// not make the joiner's stack wait for work that depends on that join returning.
static inline __attribute__((always_inline)) struct kova_cpu_ready *kova_cpu_take(struct kova_cpu_slots *cpu, struct kova_group *g) {
    struct kova_cpu_queue *q = &cpu->ready;
    if (g == NULL && cpu->woken.first != NULL && (q->first == NULL || !kova_cpu_start_due(cpu, q->first))) q = &cpu->woken;
    struct kova_cpu_ready *r = g == NULL ? q->first : g->ready != NULL ? &g->ready->cpu_ready : NULL;
    if (r == NULL) return NULL;
    if (r->prev != NULL) r->prev->next = r->next;
    else q->first = r->next;
    if (r->next != NULL) r->next->prev = r->prev;
    else q->last = r->prev;
    if (r->task == NULL) cpu->woken_count--;
    else {
        // Both lists are oldest first, so the task is its group's first.
        g = r->task->group;
        g->ready = r->task->queued;
        if (g->ready == NULL) g->ready_tail = NULL;
    }
    if (cpu->ready.first == NULL && cpu->woken.first == NULL) __atomic_store_n(&cpu->switch_at, 0, __ATOMIC_RELAXED);
    return r;
}

#ifdef KOVA_CPU_FIBERS
// Check for work and release the scheduler lock, starting a looker if needed.
static void kova_cpu_unlock(struct kova_cpu_slots *cpu);
static void kova_cpu_park_dropping(struct kova_word_lock *lock);
static void kova_cpu_yield_to(struct kova_cpu_slots *cpu, struct kova_cpu_ready *next);
static struct kova_cpu_wake *kova_cpu_stack_wake(struct kova_cpu_stack *f);
static void kova_cpu_join_stack(void (*run)(void *), void *job);
static void kova_cpu_dispatch(struct kova_cpu_ready *r);
#else
static void kova_cpu_worker(void *job);

// Transfer the caller's slot under the scheduler lock, to what the caller then gives
// `kova_cpu_dispatch` without the lock, or frees it.
static struct kova_cpu_ready *kova_cpu_handoff(struct kova_cpu_slots *cpu) {
    struct kova_cpu_ready *r = kova_cpu_take(cpu, NULL);
    if (r == NULL) cpu->running--;
    return r;
}

#endif

// The waiting stack may be gone once the baton is given.
static void kova_cpu_grant(struct kova_cpu_wake *w) {
    kova_baton_give(&w->granted);
}

#ifndef KOVA_CPU_FIBERS
// Run what a slot was given to: a suspended stack on its thread, a task on a thread.
static void kova_cpu_dispatch(struct kova_cpu_ready *r) {
    if (r == NULL) return;
    if (r->task != NULL) kova_thread_go(kova_cpu_worker, r->task, r->task->at);
    else kova_cpu_grant((struct kova_cpu_wake *)r);
}

static void kova_cpu_worker(void *job) {
    struct kova_cpu_slots *cpu = kova_cpu_current();
    kova_cpu_slot = cpu;
    struct kova_task *t = job;
    struct kova_cpu_ready *next;
    do {
        const uint64_t turn = t->cpu_ready.turn;
        kova_task_run(t);
        kova_word_lock_take(&cpu->lock);
        if (turn != 0 && turn == cpu->turn) cpu->turn = 0;
        // With one usable CPU, whoever spawns can't go on until this thread stops. Let it run
        // once with the slot still held, so that it queues all it has: given up at once, the
        // slot goes to its next task alone, a wake and two context switches for each.
        if (cpu->ready.first == NULL && cpu->woken.first == NULL && kova_spins() == 0) {
            kova_word_lock_drop(&cpu->lock);
            kova_sys_yield();
            kova_word_lock_take(&cpu->lock);
        }
        next = kova_cpu_handoff(cpu);
        kova_word_lock_drop(&cpu->lock);
        t = next != NULL ? next->task : NULL;
    } while (t != NULL);
    kova_cpu_slot = NULL;
    kova_cpu_dispatch(next);
}

#endif

// `os::task_pool(job)`: queue a CPU task and borrow a thread only for an available slot.
KOVA_RT void kova_os_task_pool(void *job, const char *at) {
#ifdef KOVA_SYS_THREAD_NEVER_SLEEPS
    kova_io_enqueue(job, at);
#else
    struct kova_cpu_slots *cpu = kova_cpu_current();
    if (cpu == NULL) kova_panic("a library CPU task needs an export call", at);
    struct kova_task *t = job;
    kova_word_lock_take(&cpu->lock);
    if (cpu->limit == 0) cpu->limit = kova_usable_cpus();
#ifdef KOVA_CPU_FIBERS
    t->cpu_ready.task = t;
    kova_cpu_push(cpu, &cpu->ready, &t->cpu_ready);
    // Start the group's first wave in parallel instead of making each
    // waking thread wake the next. Two jobs and two slots leave work for
    // the existing looker. After that wave let carriers drain the queue:
    // a wake per tiny task costs more than the task itself.
    if (cpu->ready.first != cpu->ready.last && cpu->running + 1 < cpu->limit &&
        cpu->main == NULL && t->group->starts < cpu->limit) {
        t->group->starts++;
        struct kova_cpu_ready *r = kova_cpu_take(cpu, NULL);
        cpu->running++;
        kova_word_lock_drop(&cpu->lock);
        kova_cpu_dispatch(r);
    } else kova_cpu_unlock(cpu);
#else
    const bool available = cpu->running < cpu->limit;
    if (available) cpu->running++;
    else {
        t->cpu_ready.task = t;
        kova_cpu_push(cpu, &cpu->ready, &t->cpu_ready);
    }
    kova_word_lock_drop(&cpu->lock);
    if (!available) return;
#ifdef KOVA_TASKS_SUSPEND
    if (kova_io_defer_cpu_start(t)) return;
#endif
    // The task may have ended, and its record be gone, once the thread has it.
    struct kova_group *g = t->group;
    __atomic_store_n(&g->given, t, __ATOMIC_RELAXED);
    g->given_to = kova_thread_go(kova_cpu_worker, t, t->at);
#endif
#endif
}

// Wait on the original thread. The node is in a queue, or known to the
// one that will grant it, until the slot is its own.
static void kova_cpu_await(struct kova_cpu_wake *w) {
    kova_baton_take(&w->granted);
}

#ifdef KOVA_SYS_THREAD_NEVER_SLEEPS
// A page runs even CPU tasks on its one queue. There is no worker slot to
// lend to another thread during a wait or to take back on a callback.
KOVA_FN struct kova_cpu_slots *kova_cpu_pause(void) { return NULL; }
KOVA_FN void kova_cpu_resume(struct kova_cpu_slots *cpu) { (void)cpu; }
KOVA_FN void kova_cpu_switch(void) { kova_io_switch(); }
#else
KOVA_FN struct kova_cpu_slots *kova_cpu_pause(void) {
    struct kova_cpu_slots *cpu = kova_cpu_slot;
    if (cpu == NULL) return NULL;
    const struct kova_sys_c_error saved = kova_sys_c_error();
    kova_cpu_slot = NULL;
    kova_word_lock_take(&cpu->lock);
#ifdef KOVA_CPU_FIBERS
    cpu->running--;
    kova_cpu_unlock(cpu);
#else
    struct kova_cpu_ready *next = kova_cpu_handoff(cpu);
    kova_word_lock_drop(&cpu->lock);
    kova_cpu_dispatch(next);
#endif
    kova_sys_c_error_restore(saved);
    return cpu;
}

KOVA_FN void kova_cpu_resume(struct kova_cpu_slots *cpu) {
    if (cpu == NULL) return;
    const struct kova_sys_c_error saved = kova_sys_c_error();
    struct kova_cpu_wake w = {0};
    kova_word_lock_take(&cpu->lock);
    const bool available = cpu->limit == 0 || cpu->running < cpu->limit;
    if (available) {
#ifdef KOVA_CPU_FIBERS
        // Unlike a dispatch, a returning system call can consume a free
        // slot without taking a stack off the queue.
        if (cpu->woken.first != NULL) kova_cpu_demand(cpu, false);
#endif
        cpu->running++;
    } else kova_cpu_push(cpu, &cpu->woken, &w.ready);
    kova_word_lock_drop(&cpu->lock);
    if (!available) kova_cpu_await(&w);
    kova_cpu_slot = cpu;
    kova_sys_c_error_restore(saved);
}

// Keep the handoff frame off the common switch point with no queued work.
__attribute__((noinline)) static void kova_cpu_switch_due(struct kova_cpu_slots *cpu, uint64_t at) {
    const uint64_t now = kova_sys_monotonic();
    if (at == KOVA_CPU_UNTIMED) {
        __atomic_compare_exchange_n(&cpu->switch_at, &at, now + KOVA_CPU_QUANTUM_NS, false, __ATOMIC_RELAXED, __ATOMIC_RELAXED);
        return;
    }
    if (now < at) return;
    const struct kova_sys_c_error saved = kova_sys_c_error();
    kova_word_lock_take(&cpu->lock);
    // Recheck under the lock: only one contender yields per quantum, and only
    // to existing work. Hand off before requeuing this stack so it cannot
    // pick itself. The yielded stack joins the same queue as waking stacks.
    if (__atomic_load_n(&cpu->switch_at, __ATOMIC_RELAXED) != at) {
        kova_word_lock_drop(&cpu->lock);
    } else {
#ifdef KOVA_CPU_FIBERS
        struct kova_cpu_ready *next = kova_cpu_take(cpu, NULL);
        if (kova_cpu_can_park()) {
            kova_cpu_yield_to(cpu, next);
            kova_sys_c_error_restore(saved);
            return;
        }
#else
        struct kova_cpu_ready *next = kova_cpu_handoff(cpu);
#endif
        struct kova_cpu_wake w = {0};
        kova_cpu_push(cpu, &cpu->woken, &w.ready);
        __atomic_store_n(&cpu->switch_at, now + KOVA_CPU_QUANTUM_NS, __ATOMIC_RELAXED);
#ifdef KOVA_CPU_FIBERS
        kova_cpu_unlock(cpu);
#else
        kova_word_lock_drop(&cpu->lock);
#endif
        kova_cpu_dispatch(next);
        kova_cpu_await(&w);
    }
    kova_sys_c_error_restore(saved);
}

KOVA_FN void kova_cpu_switch(void) {
    struct kova_cpu_slots *cpu = kova_cpu_slot;
    if (cpu == NULL) return;
    const uint64_t at = __atomic_load_n(&cpu->switch_at, __ATOMIC_RELAXED);
    if (at != 0) kova_cpu_switch_due(cpu, at);
}
#endif

// Whether a join may run a task on its own stack: a task counts on `KOVA_STACK_SIZE`, so all
// but 1 MiB of that must be left. Deeper, or on a smaller stack, a thread takes the task. Each
// join in a tree of groups that divide their work takes a few hundred bytes to a few KiB, so
// those run tasks all the way down.
static bool kova_cpu_has_room(void) {
#if __has_feature(thread_sanitizer)
    if (kova_call_depth > KOVA_CALL_DEPTH_MAX / 8) return false;
#endif
    return kova_stack_left((uintptr_t)__builtin_frame_address(0)) >= KOVA_STACK_SIZE - ((size_t)1 << 20);
}

static struct kova_task *kova_cpu_help(struct kova_cpu_slots *cpu, struct kova_group *g) {
    if (cpu == NULL || (kova_cpu_slot == NULL && !kova_cpu_has_room())) return NULL;
    kova_word_lock_take(&cpu->lock);
    struct kova_cpu_ready *r = kova_cpu_slot != NULL || cpu->running < cpu->limit ? kova_cpu_take(cpu, g) : NULL;
    if (r != NULL && kova_cpu_slot == NULL) {
        cpu->running++;
        kova_cpu_slot = cpu;
    }
    kova_word_lock_drop(&cpu->lock);
    return r != NULL ? r->task : NULL;
}

#ifndef KOVA_CPU_FIBERS
// The last task the group gave a thread, if that one hasn't started it: it is likely still waking,
// while this stack is here. The task brings the slot it was given, so a joiner with one of its own
// gives that up. Its group is locked. It costs a start nothing: the thread takes its job by the
// same exchange that the claim has to win.
static struct kova_task *kova_cpu_take_back(struct kova_cpu_slots *cpu, struct kova_group *g) {
#ifdef KOVA_SYS_THREAD_NEVER_SLEEPS
    (void)cpu;
    (void)g;
    return NULL;
#else
    struct kova_task *t = __atomic_load_n(&g->given, __ATOMIC_RELAXED);
    if (cpu == NULL || t == NULL || g->given_to == NULL || !kova_cpu_has_room() || !kova_thread_take_back(g->given_to)) return NULL;
    __atomic_store_n(&g->given, NULL, __ATOMIC_RELAXED);
    if (kova_cpu_slot != NULL) kova_cpu_pause();
    kova_cpu_slot = cpu;
    return t;
#endif
}

#endif

// A join without room to run another task continues on a fresh stack.
// The slot goes there with it and comes back as the group ends.
struct kova_cpu_join {
    struct kova_group *group;
    struct kova_task *first;
    struct kova_cpu_wake joiner;
};

KOVA_FN void kova_group_wait(struct kova_group *g);

static void kova_cpu_join_job(void *job) {
    struct kova_cpu_join *j = job;
    kova_cpu_slot = kova_cpu_current();
    kova_task_run(j->first);
    kova_group_wait(j->group);
#ifdef KOVA_CPU_FIBERS
    if (j->joiner.stack != NULL) {
        kova_cpu_wake_stack(j->joiner.stack);
        return;
    }
#endif
    kova_cpu_slot = NULL;
    kova_cpu_grant(&j->joiner);
}

static void kova_cpu_join_apart(struct kova_group *g, struct kova_task *t) {
    struct kova_cpu_slots *cpu = kova_cpu_slot;
    struct kova_cpu_join j = {.group = g, .first = t};
#ifdef KOVA_CPU_FIBERS
    if (kova_cpu_can_park()) {
        j.joiner.stack = kova_cpu_on;
        kova_cpu_join_stack(kova_cpu_join_job, &j);
        return;
    }
#endif
    kova_cpu_slot = NULL;
    kova_thread_go(kova_cpu_join_job, &j, t->at);
    kova_cpu_await(&j.joiner);
    kova_cpu_slot = cpu;
}

// Park a join that holds a slot, its group locked, until `kova_cpu_wake_joiner`.
static void kova_cpu_join_park(struct kova_group *g) {
#ifdef KOVA_CPU_FIBERS
    if (kova_cpu_can_park()) {
        g->joiner = kova_cpu_stack_wake(kova_cpu_on);
        kova_cpu_park_dropping(&g->lock);
        kova_word_lock_take(&g->lock);
        return;
    }
#endif
    struct kova_cpu_wake w = {0};
    g->joiner = &w;
    kova_word_lock_drop(&g->lock);
    struct kova_cpu_slots *cpu = kova_cpu_pause();
    kova_cpu_await(&w);
    kova_cpu_slot = cpu;
    kova_word_lock_take(&g->lock);
}

// Queue a parked joiner for a slot itself, not once its thread has woken: the task that ended
// last has still to give up its slot, which the joiner then gets and no unstarted task.
__attribute__((noinline)) static void kova_cpu_wake_joiner(struct kova_group *g) {
    struct kova_cpu_slots *cpu = kova_cpu_current();
    kova_word_lock_take(&cpu->lock);
    // A promoted task that found a free slot has started.
    if (g->unfinished != 0 && g->ready == NULL) {
        kova_word_lock_drop(&cpu->lock);
        return;
    }
    struct kova_cpu_wake *w = g->joiner;
    g->joiner = NULL;
#ifdef KOVA_CPU_FIBERS
    kova_cpu_push(cpu, &cpu->woken, &w->ready);
    kova_cpu_unlock(cpu);
#else
    const bool available = cpu->limit == 0 || cpu->running < cpu->limit;
    if (available) cpu->running++;
    else kova_cpu_push(cpu, &cpu->woken, &w->ready);
    kova_word_lock_drop(&cpu->lock);
    if (available) kova_cpu_grant(w);
#endif
}

// At join, run this group's tasks that wait for a slot, not arbitrary work that might depend
// on the join returning. Once none does, the park releases the slot. So a parked join waits
// only for tasks that have started: of a tree's stacks, those that are no join's hold a slot
// or are queued for one.
KOVA_FN void kova_group_wait(struct kova_group *g) {
    if (g->world != NULL) {
        kova_sim_group_wait(g);
        return;
    }
    kova_cpu_switch();
    struct kova_cpu_slots *cpu = g->cpu ? kova_cpu_current() : NULL;
    bool native = true;
#ifdef KOVA_TASKS_SUSPEND
    // The I/O dispatcher must remain free to run its other fibers.
    native = kova_io_group == NULL;
    if (!native) cpu = NULL;
#endif
    const bool held = kova_cpu_slot != NULL;
    kova_word_lock_take(&g->lock);
    while (g->unfinished > 0) {
        // Check for a job under the same lock as the park decision, so a
        // concurrent promotion cannot go unnoticed.
#ifdef KOVA_TASKS_SUSPEND
        // The transport found it room here, and it takes no slot.
        struct kova_task *mine = g->io_worker != NULL ? kova_io_help(g) : NULL;
        if (mine != NULL) {
            kova_word_lock_drop(&g->lock);
            kova_task_run(mine);
            kova_word_lock_take(&g->lock);
            continue;
        }
#endif
        struct kova_task *t = kova_cpu_help(cpu, g);
#ifndef KOVA_CPU_FIBERS
        if (t == NULL) t = kova_cpu_take_back(cpu, g);
#endif
        if (t != NULL) {
            kova_word_lock_drop(&g->lock);
            if (held && !kova_cpu_has_room()) kova_cpu_join_apart(g, t);
            else {
                // A real task borrows the joiner's stack, not its simulated turn or the world
                // whose clock a Stop uses. It may also make a world of its own.
                struct kova_world *turn = kova_sim_now, *world = kova_sim_held;
                kova_sim_now = kova_sim_held = NULL;
                kova_task_run(t);
                kova_sim_now = turn;
                kova_sim_held = world;
            }
#ifndef KOVA_CPU_FIBERS
            if (!held) kova_cpu_pause();
#endif
            kova_word_lock_take(&g->lock);
        } else if (held && native) kova_cpu_join_park(g);
        else {
#ifdef KOVA_CPU_FIBERS
            if (!held) kova_cpu_pause();
            // The one root join has no slot to hand off. Keep its thread
            // so successive batches of task records reuse the same heap.
            if (native) {
                kova_park_thread(&g->lock, &g->parked, NULL, "a block's wait");
                continue;
            }
#endif
            kova_park_notified(&g->lock, &g->parked, NULL, "a block's wait");
        }
    }
    kova_word_lock_drop(&g->lock);
#ifdef KOVA_CPU_FIBERS
    // Release and reclaim for the next child as one operation. Only
    // publish the free slot when there is no next child to run here.
    if (!held) kova_cpu_pause();
#endif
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
#ifdef KOVA_TASKS_SUSPEND
    kova_io_end(g);
#endif
}
