// The sleep of a lock of `std` (`std::Mutex`, `std::ReadWriteMutex`): wait for
// a change to one of the lock's 32-bit words (`futex.h`).

#ifndef KOVA_CPU_FIBERS
// Give up the CPU slot while sleeping on the native slow path so another task can run.
static void kova_futex_sleep(uint32_t *word, uint32_t expected) {
    kova_park_check();
    struct kova_cpu_slots *cpu = kova_cpu_pause();
    kova_sys_address_wait(word, expected);
    kova_cpu_resume(cpu);
}
#endif

#ifdef KOVA_TASKS_SUSPEND
// New arrivals must not hide older sleepers. The word still decides who gets the lock;
// the bucket interlocks compare/register with wake after changing the word.
// Order: bucket -> worker inbox, never reverse.
struct kova_word_wait {
    struct kova_waiter *waiter;
    struct kova_word_wait *next, **link;
    const uint32_t *key;
    bool tried_native;
};

static struct kova_word_waits {
    struct kova_word_lock lock;
    struct kova_word_wait *first, **tail;
} kova_word_waits[64];

static struct kova_word_waits *kova_word_bucket(const uint32_t *word) {
    return &kova_word_waits[((uintptr_t)word >> 2) % 64];
}

static void kova_word_enqueue(struct kova_word_waits *b, struct kova_word_wait *s) {
    s->link = b->first == NULL ? &b->first : b->tail;
    *s->link = s;
    b->tail = &s->next;
}

static void kova_word_unlink(struct kova_word_waits *b, struct kova_word_wait *s) {
    *s->link = s->next;
    if (s->next != NULL) s->next->link = s->link;
    else b->tail = s->link;
    s->link = NULL;
}

static void kova_futex_wait(uint32_t *word, uint32_t expected, const char *at) {
#ifndef KOVA_CPU_FIBERS
    if (kova_io_group == NULL) {
        kova_futex_sleep(word, expected);
        return;
    }
#endif
    struct kova_word_waits *b = kova_word_bucket(word);
    kova_word_lock_take(&b->lock);
    if (__atomic_load_n(word, __ATOMIC_RELAXED) == expected) {
        struct kova_word_wait s = {.key = word};
        kova_word_enqueue(b, &s);
        kova_park_notified(&b->lock, &s.waiter, NULL, at);
        if (s.link != NULL) kova_word_unlink(b, &s);
    }
    kova_word_lock_drop(&b->lock);
}

// A word wait has no stop or deadline. Unlink before notifying, so a
// second unlock reaches the next sleeper even before the first runs.
// Never read the word here: the last unlock may already have freed it.
static void kova_futex_wake(uint32_t *word, int n) {
    struct kova_word_waits *b = kova_word_bucket(word);
    struct kova_thread_state *state = kova_word_lock_take(&b->lock);
    struct kova_word_wait *s = b->first;
#if !defined(KOVA_SYS_THREAD_NEVER_SLEEPS) && !defined(KOVA_CPU_FIBERS)
    // Give a kernel sleeper one chance before each suspended contender.
    // Neither kind can then keep the other asleep. Drop the bucket for
    // the syscall: even the head may be gone when we get it back.
    while (s != NULL && s->key != word) s = s->next;
    if (n == 1 && s != NULL && !s->tried_native) {
        s->tried_native = true;
        kova_word_lock_drop_on(&b->lock, state);
        if (kova_sys_address_wake_one(word)) return;
        state = kova_word_lock_take(&b->lock);
        s = b->first;
    }
#endif
    for (; s != NULL && n != 0; s = s->next) {
        if (s->key != word) continue;
        kova_word_unlink(b, s);
        kova_notify(s->waiter);
        n--;
    }
    kova_word_lock_drop_on(&b->lock, state);
#ifndef KOVA_CPU_FIBERS
    if (n != 0) kova_sys_address_wake(word, n);
#endif
}
#else
#define kova_futex_wait(word, expected, at) kova_futex_sleep((word), (expected))
#define kova_futex_wake(word, n) kova_sys_address_wake((word), (n))
#endif

// The simulated world whose turns a `lock` at `at` runs in, NULL for none: there, which
// it is when the world's `kova_sim_now` here and its turn is this task's, the `lock` is a
// switch point, taken here.
__attribute__((noinline)) static bool kova_lock_sim_turn(struct kova_world *w, const char *at) {
    if (w->turns == NULL || __atomic_load_n(&w->holder, __ATOMIC_RELAXED) != kova_task_id(kova_task_now)) return false;
    kova_sim_turn(w, at);
    return true;
}

static inline struct kova_world *kova_lock_turn(const char *at) {
    struct kova_world *w = kova_sim_now;
    if (w != NULL && kova_lock_sim_turn(w, at)) return w;
    kova_cpu_switch();
    return NULL;
}

// Before a wait in world `w`'s turns (NULL for none) for a lock of type `type`, held in
// world `held`'s turns, by `owner` if one task holds it alone: it must be held in `w`'s
// turns, by a task of the turns or by their root, which locked it before they began.
// Provisional, the stricter side: a lock held in a world's turns and waited for outside
// them, or the other way, would be woken in an order no seed decides. The two fields are
// read as they stand: a holder that just locked may not have written them yet, which can
// let one wait through unchecked, never panic a program that keeps to the rule.
static void kova_lock_check_world(const struct kova_world *held, uintptr_t owner, struct kova_world *w, const char *type, const char *at) {
    if (held == w) return;
    if (w != NULL && held == NULL && owner == w->turns->root_id) return;
    char reason[512];
    snprintf(reason, sizeof reason, "a %s is locked by a task in a testing::World's seeded turns and by a task outside them, as a task of a `taskgroup` on a real `io` or `cpu`: share the mutex only among the tasks of that world's blocks", type);
    kova_panic(reason, at);
}

// A suspended holder can be waiting for this very worker. Run other
// stacks instead of spinning on a word that cannot change in the meantime.
static inline uint32_t kova_lock_spin(uint32_t *word) {
#ifdef KOVA_TASKS_SUSPEND
#ifdef KOVA_CPU_FIBERS
    if (kova_cpu_can_park()) return __atomic_load_n(word, __ATOMIC_RELAXED);
#endif
    if (kova_io_group != NULL) return __atomic_load_n(word, __ATOMIC_RELAXED);
#endif
    return kova_word_spin(word);
}

// The contended real lock shared by Mutex and the exclusive gate of ReadWriteMutex.
// A sleeper marks the word 2 first and reacquires as 2 because others may still sleep.
static inline void kova_lock_word_wait(uint32_t *word, struct kova_world *const *held, const char *type, const char *at) {
    uint32_t s = kova_lock_spin(word);
    if (s == 0 && __atomic_compare_exchange_n(word, &s, 1, false, __ATOMIC_ACQUIRE, __ATOMIC_RELAXED)) return;
    for (;;) {
        if (s != 2 && __atomic_exchange_n(word, 2, __ATOMIC_ACQUIRE) == 0) return;
        kova_lock_check_world(__atomic_load_n(held, __ATOMIC_RELAXED), 0, NULL, type, at);
        kova_futex_wait(word, 2, at);
        s = kova_lock_spin(word);
    }
}

// A task that locks a lock of type `type` that it holds already, at `at`.
__attribute__((noreturn, cold, noinline)) static void kova_lock_held(const char *type, const char *at) {
    char reason[512];
    snprintf(reason, sizeof reason, "this task holds the %s already, in a `lock` around this one, so it would wait for itself: pass the data that `lock` gives, not the mutex", type);
    kova_panic(reason, at);
}

#ifdef KOVA_TASKS_SUSPEND
// The C call of a task that a helper thread runs for it, with the locks the task holds meanwhile.
struct kova_io_c_work {
    void (*run)(void *);
    void *args;
    const char *at;
    uintptr_t lock_owner;
    const struct kova_rw_hold *read_holds;
#ifdef KOVA_TRACE
    struct kova_trace_jump trace;
#endif
};

// The caller cannot leave its lexical locks while borrowed work runs. Keep
// this separately from the helper's scheduler state and its own holds.
#define kova_io_c_current (kova_state_here()->io_c_current)

// What a thread keeps for the task it runs. A transport saves it as it suspends the task's stack
// and restores it as that stack runs again; a new stack starts from zeros and its task's `caller`.
// A `_Thread_local` of the runtime's that a task needs after a wait goes here too.
struct kova_io_locals {
#ifdef KOVA_CPU_FIBERS
    struct kova_group *io_group;
#endif
    const char *caller;
    void *task;
    uint64_t root_id;
#ifdef KOVA_TRACE
    struct kova_frame *trace;
#endif
    struct kova_world *sim_held;
    struct kova_rw_hold *rw_holds;
#if __has_feature(thread_sanitizer)
    unsigned call_depth; // Each fiber has its own TSan call stack.
#endif
    struct kova_sys_c_error error;
};

KOVA_FN struct kova_io_locals kova_io_save_state(const struct kova_thread_state *state) {
    return (struct kova_io_locals){.caller = kova_caller, .task = state->task, .root_id = state->root_id,
#ifdef KOVA_CPU_FIBERS
                                  .io_group = state->io_group,
#endif
#ifdef KOVA_TRACE
                                  .trace = state->top,
#endif
                                  .sim_held = state->sim_held, .rw_holds = state->rw_holds,
#if __has_feature(thread_sanitizer)
                                  .call_depth = state->call_depth,
#endif
                                 };
}

KOVA_FN struct kova_io_locals kova_io_save(void) {
    struct kova_io_locals l = kova_io_save_state(kova_state_here());
    l.error = kova_sys_c_error();
    return l;
}

KOVA_FN void kova_io_restore_state(struct kova_thread_state *state, struct kova_io_locals l) {
    kova_caller = l.caller;
    state->task = l.task;
#ifdef KOVA_CPU_FIBERS
    state->io_group = l.io_group;
#endif
    state->root_id = l.root_id;
#ifdef KOVA_TRACE
    state->top = l.trace;
#endif
    state->sim_held = l.sim_held;
    state->rw_holds = l.rw_holds;
#if __has_feature(thread_sanitizer)
    state->call_depth = l.call_depth;
#endif
}

KOVA_FN void kova_io_restore(struct kova_io_locals l) {
    kova_io_restore_state(kova_state_here(), l);
    kova_sys_c_error_restore(l.error);
}
#endif

// The `lock` statement uses a futex for threads waiting on a real-world mutex. In a
// simulated world it tracks the holder and wakes waiting turns on unlock. No stop
// interrupts a mutex wait; the holder releases the mutex on leaving its `lock` block.
struct kova_mutex {
    // 0 free; 1 held; 2 held, and a thread may sleep on it, which the unlock wakes. The
    // lock and unlock order the data: acquire, release.
    uint32_t state;
    // The task that holds it, `kova_lock_id`, zero while it is free, and the world whose
    // turns it is held in, NULL for none. Written by the holder, read by a task that
    // waits, which only compares them, so relaxed.
    uintptr_t owner;
    struct kova_world *world;
    // A world's tasks that wait for it, touched only in that world's turns: the mutex is
    // then held in them, or by their root.
    struct kova_turn **waiting;
    size_t waiting_count;
    size_t waiting_capacity;
};

// `os::mutex_new()`.
KOVA_RT void *kova_os_mutex_new(const char *at) {
    struct kova_mutex *m = kova_alloc(sizeof *m, at);
    *m = (struct kova_mutex){0};
    return m;
}

// `os::mutex_free(state)`.
KOVA_RT void kova_os_mutex_free(void *state, const char *at) {
    (void)at;
    struct kova_mutex *m = state;
    free(m->waiting);
    free(m);
}

static const char kova_mutex_why[] = "waits to lock a std::Mutex that another task holds";
static const char kova_mutex_fix[] = "lock mutexes in one order in every task, and wait for no other task inside a `lock`";

// Before a wait in world `w`'s turns (NULL for none): `m`, held, must be held in them
// (`kova_lock_check_world`).
static void kova_mutex_check_world(const struct kova_mutex *m, struct kova_world *w, const char *at) {
    kova_lock_check_world(__atomic_load_n(&m->world, __ATOMIC_RELAXED), __atomic_load_n(&m->owner, __ATOMIC_RELAXED), w, "std::Mutex", at);
}

// The wait of a `lock` that found `m` held, in world `w`'s turns (NULL for none): returns
// once it holds it. In a world's turns the wait gives up the turn, through the world's
// hook, and never sleeps on the word, so tasks that wait on each other panic as a deadlock.
__attribute__((noinline)) static void kova_mutex_wait(struct kova_mutex *m, struct kova_world *w, const char *at) {
    uintptr_t owner = __atomic_load_n(&m->owner, __ATOMIC_RELAXED);
    if (owner == kova_lock_id(kova_task_now)) kova_lock_held("std::Mutex", at);
#ifdef KOVA_TASKS_SUSPEND
    if (kova_task_now == NULL && kova_io_c_current != NULL && owner == kova_io_c_current->lock_owner)
        kova_lock_held("std::Mutex", at);
#endif
    if (w != NULL) {
        for (;;) {
            kova_mutex_check_world(m, w, at);
            if (m->waiting_count == m->waiting_capacity) {
                m->waiting_capacity = m->waiting_capacity == 0 ? 4 : m->waiting_capacity * 2;
                m->waiting = kova_resize(m->waiting, m->waiting_capacity, sizeof *m->waiting, at);
            }
            m->waiting[m->waiting_count++] = kova_sim_me(w);
            kova_sim_wait(w, NULL, kova_mutex_why, kova_mutex_fix, at);
            uint32_t s = 0;
            if (__atomic_compare_exchange_n(&m->state, &s, 1, false, __ATOMIC_ACQUIRE, __ATOMIC_RELAXED)) return;
        }
    }
    kova_lock_word_wait(&m->state, &m->world, "std::Mutex", at);
}

// A `lock`, at `at`: waits until no task holds the mutex, then holds it. In a simulated
// world's turns, which this thread runs in when the world's `kova_sim_now` here and its
// turn is this task's, it is a switch point, and a wait gives up the turn. A task that
// holds the mutex already would wait for itself, and panics.
KOVA_FN void kova_mutex_lock(void *state, const char *at) {
    struct kova_mutex *m = state;
    struct kova_world *w = kova_lock_turn(at);
    uint32_t s = 0;
    if (!__atomic_compare_exchange_n(&m->state, &s, 1, false, __ATOMIC_ACQUIRE, __ATOMIC_RELAXED)) kova_mutex_wait(m, w, at);
    __atomic_store_n(&m->owner, kova_lock_id(kova_task_now), __ATOMIC_RELAXED);
    __atomic_store_n(&m->world, w, __ATOMIC_RELAXED);
}

// The end of a `lock`'s block, by any way out: the mutex is free, and a thread that sleeps
// on it, and every task of a world that waits for it, checks again. In a world's turns,
// the task that unlocks holds the turn.
KOVA_FN void kova_mutex_unlock(void *state) {
    struct kova_mutex *m = state;
    __atomic_store_n(&m->owner, 0, __ATOMIC_RELAXED);
    __atomic_store_n(&m->world, NULL, __ATOMIC_RELAXED);
    for (size_t i = 0; i < m->waiting_count; i++) kova_sim_wake(m->waiting[i]);
    m->waiting_count = 0;
    if (__atomic_exchange_n(&m->state, 0, __ATOMIC_RELEASE) == 2) kova_futex_wake(&m->state, 1);
}

// A shared hold, the record a bare `lock` of a `std::ReadWriteMutex` keeps in its block:
// the mutex's state, the task that holds it, `kova_lock_id`, and the hold made before it on
// the thread. A thread's holds are a list, so a task that locks what it reads panics
// instead of waiting for itself; a thread that waits for a block runs the block's tasks of
// the pool on it, whose holds name other tasks and come off first: `kova_rw_holds` (`turns.h`).
struct kova_rw_hold {
    void *state;
    uintptr_t task;
    struct kova_rw_hold *next;
};

// Reader-writer mutex, like Go's `sync.RWMutex` but on futex words. A waiting writer holds
// back new readers. When the writer unlocks, the readers that waited for it enter before
// the next writer, so neither side starves.
// - A reader adds one to `readers`. While a writer is pending or writes, `readers` is less
//   `KOVA_RW_PENDING`, so the reader finds it below zero, is turned away, and waits for a
//   token of `reader_sem` (or its batch's release where tasks suspend).
// - A writer takes `writer`, Rust's futex mutex, so writers come one at a time; then it
//   takes `KOVA_RW_PENDING` off `readers`, and waits for a token of `writer_sem` until the
//   readers counted there, `departing`, have left: the last of them gives it.
// - A writer that unlocks gives `KOVA_RW_PENDING` back, releases all readers it
//   turned away, then frees `writer`: the next writer waits for those readers to leave.
// Then which task holds `writer` and in which simulated world's turns, the world of the
// readers, and the turns of that world's tasks that wait, which every unlock wakes, as a
// `std::Mutex`'s. No stop interrupts a wait.
struct kova_sem {
    // Tokens: a thread that takes one sleeps on the word while it reads 0.
    uint32_t tokens;
    // Threads that may sleep on `tokens`, so a give with none skips the wake.
    uint32_t sleepers;
};

struct kova_rwmutex {
    // The readers that hold it or wait for a token, less `KOVA_RW_PENDING` while a writer
    // holds `writer` (encoded with a phase bit where tasks suspend). The lock and
    // unlock order the data, as every count below.
    uint32_t readers;
    // The readers a pending writer waits to leave: the last gives it a token of `writer_sem`.
    int32_t departing;
    // The world of the readers counted in `readers`, written only when it changes.
    struct kova_world *readers_world;
    // Readers, the writer and the threads that wait each write a cache line of their own, so
    // a writer handing over to the next doesn't take the readers' line back and forth, nor
    // does a thread that spins for a token.
    char readers_apart[64];
    // 0 free; 1 held by a writer; 2 held, and a thread may sleep on it.
    uint32_t writer;
    // The task that holds `writer`, `kova_lock_id`, pending or writing, zero while none
    // does, and the world whose turns it is held in, NULL for none. Only compared, so
    // relaxed.
    uintptr_t owner;
    struct kova_world *world;
    // A world's tasks that wait for it, touched only in that world's turns.
    struct kova_turn **waiting;
    size_t waiting_count;
    size_t waiting_capacity;
    char writer_apart[64];
#ifndef KOVA_TASKS_SUSPEND
    struct kova_sem reader_sem;
#endif
    struct kova_sem writer_sem;
};

#define KOVA_RW_PENDING (1 << 30)

#ifdef KOVA_TASKS_SUSPEND
// Count and phase must change together: a late reader behind the next
// writer must not consume a wake meant for the preceding batch. Bias the
// signed count into the low 31 bits, toggling the high bit only on release.
// One bit suffices: no second writer can finish until this reader leaves.
#define KOVA_RW_BASE KOVA_RW_PENDING
#define KOVA_RW_PHASE (UINT32_C(1) << 31)
#define KOVA_RW_RELEASE (KOVA_RW_PENDING + KOVA_RW_PHASE)
static int32_t kova_rw_count(uint32_t readers) {
    return (int32_t)(readers & ~KOVA_RW_PHASE) - KOVA_RW_BASE;
}
#else
#define KOVA_RW_BASE 0
#define KOVA_RW_RELEASE KOVA_RW_PENDING
static int32_t kova_rw_count(uint32_t readers) {
    return (int32_t)readers;
}
#endif

static const char kova_rwmutex_why[] = "waits to lock a std::ReadWriteMutex that another task holds";

// `os::rwmutex_new()`.
KOVA_RT void *kova_os_rwmutex_new(const char *at) {
    struct kova_rwmutex *m = kova_alloc(sizeof *m, at);
    *m = (struct kova_rwmutex){.readers = KOVA_RW_BASE};
    return m;
}

// `os::rwmutex_free(state)`.
KOVA_RT void kova_os_rwmutex_free(void *state, const char *at) {
    (void)at;
    struct kova_rwmutex *m = state;
    free(m->waiting);
    free(m);
}

static void kova_rwmutex_check_held_by(struct kova_rwmutex *m, uintptr_t owner,
                                      const struct kova_rw_hold *holds, const char *at) {
    if (__atomic_load_n(&m->owner, __ATOMIC_RELAXED) == owner) kova_lock_held("std::ReadWriteMutex", at);
    for (const struct kova_rw_hold *h = holds; h != NULL; h = h->next) {
        if (h->state == m && h->task == owner) kova_lock_held("std::ReadWriteMutex", at);
    }
}

// The task panics if it holds `m` already, shared or exclusive.
static void kova_rwmutex_check_held(struct kova_rwmutex *m, const char *at) {
    kova_rwmutex_check_held_by(m, kova_lock_id(kova_task_now), kova_rw_holds, at);
#ifdef KOVA_TASKS_SUSPEND
    if (kova_task_now == NULL && kova_io_c_current != NULL)
        kova_rwmutex_check_held_by(m, kova_io_c_current->lock_owner, kova_io_c_current->read_holds, at);
#endif
}

// Before a wait in world `w`'s turns (NULL for none) for the writer of `m`, or for its
// readers (`readers`): those must hold it in `w`'s turns (`kova_lock_check_world`). The
// root of the turns reads it from before they began as if alone.
static void kova_rwmutex_check_world(struct kova_rwmutex *m, bool readers, struct kova_world *w, const char *at) {
    if (!readers) {
        kova_lock_check_world(__atomic_load_n(&m->world, __ATOMIC_RELAXED), __atomic_load_n(&m->owner, __ATOMIC_RELAXED), w, "std::ReadWriteMutex", at);
        return;
    }
    uintptr_t owner = 0;
    if (w != NULL) {
        const struct kova_turns *s = w->turns;
        const uintptr_t root = s->root_id;
        const struct kova_rw_hold *holds = s->now == &s->root ? kova_rw_holds : s->root_holds;
        for (const struct kova_rw_hold *h = holds; h != NULL; h = h->next) {
            if (h->state == m && h->task == root) owner = root;
        }
    }
    kova_lock_check_world(__atomic_load_n(&m->readers_world, __ATOMIC_RELAXED), owner, w, "std::ReadWriteMutex", at);
}

// In world `w`'s turns, the task gives up the turn until an unlock of `m` wakes it, and
// never sleeps on a word, so tasks that wait on each other panic as a deadlock.
static void kova_rwmutex_sim_wait(struct kova_rwmutex *m, struct kova_world *w, const char *at) {
    if (m->waiting_count == m->waiting_capacity) {
        m->waiting_capacity = m->waiting_capacity == 0 ? 4 : m->waiting_capacity * 2;
        m->waiting = kova_resize(m->waiting, m->waiting_capacity, sizeof *m->waiting, at);
    }
    m->waiting[m->waiting_count++] = kova_sim_me(w);
    kova_sim_wait(w, NULL, kova_rwmutex_why, kova_mutex_fix, at);
}

// Every task of a world that waits for `m` looks again. Real threads find none.
static void kova_rwmutex_wake_world(struct kova_rwmutex *m) {
    if (m->waiting_count == 0) return;
    for (size_t i = 0; i < m->waiting_count; i++) kova_sim_wake(m->waiting[i]);
    m->waiting_count = 0;
}

static bool kova_sem_try(struct kova_sem *s) {
    uint32_t t = __atomic_load_n(&s->tokens, __ATOMIC_RELAXED);
    while (t > 0) {
        if (__atomic_compare_exchange_n(&s->tokens, &t, t - 1, true, __ATOMIC_ACQUIRE, __ATOMIC_RELAXED)) return true;
    }
    return false;
}

// Takes a token of `s`, one of `m`'s, given once the writer of `m` unlocks or, for a
// writer (`readers`), once the readers it waits for have left; in world `w`'s turns (NULL
// for none).
static void kova_rwmutex_take(struct kova_rwmutex *m, struct kova_sem *s, bool readers, struct kova_world *w, const char *at) {
    for (int spin = w != NULL ? 0 : kova_spins(); spin > 0; spin--) {
        if (kova_sem_try(s)) return;
        kova_spin();
    }
    for (;;) {
        if (kova_sem_try(s)) return;
        kova_rwmutex_check_world(m, readers, w, at);
        if (w != NULL) {
            kova_rwmutex_sim_wait(m, w, at);
            continue;
        }
        // Either the give sees this sleeper or the sleep sees the token.
        __atomic_add_fetch(&s->sleepers, 1, __ATOMIC_SEQ_CST);
        if (__atomic_load_n(&s->tokens, __ATOMIC_SEQ_CST) == 0) kova_futex_wait(&s->tokens, 0, at);
        __atomic_sub_fetch(&s->sleepers, 1, __ATOMIC_RELAXED);
    }
}

static void kova_sem_give(struct kova_sem *s, uint32_t n) {
    __atomic_add_fetch(&s->tokens, n, __ATOMIC_SEQ_CST);
    if (__atomic_load_n(&s->sleepers, __ATOMIC_SEQ_CST) > 0) kova_futex_wake(&s->tokens, (int)n);
}

#ifdef KOVA_TASKS_SUSPEND
static void kova_rwmutex_read_wait(struct kova_rwmutex *m, uint32_t phase, struct kova_world *w, const char *at) {
    for (;;) {
        const uint32_t current = __atomic_load_n(&m->readers, __ATOMIC_ACQUIRE);
        if ((current & KOVA_RW_PHASE) != phase) return;
        kova_rwmutex_check_world(m, false, w, at);
        if (w != NULL) kova_rwmutex_sim_wait(m, w, at);
        else kova_futex_wait(&m->readers, current, at);
    }
}
#endif

// The wait of a `lock mut` that found `writer` held, as `kova_mutex_wait`'s.
static void kova_rwmutex_writer_wait(struct kova_rwmutex *m, struct kova_world *w, const char *at) {
    if (w != NULL) {
        for (;;) {
            kova_rwmutex_check_world(m, false, w, at);
            kova_rwmutex_sim_wait(m, w, at);
            uint32_t s = 0;
            if (__atomic_compare_exchange_n(&m->writer, &s, 1, false, __ATOMIC_ACQUIRE, __ATOMIC_RELAXED)) return;
        }
    }
    kova_lock_word_wait(&m->writer, &m->world, "std::ReadWriteMutex", at);
}

// Keep the four reader/writer operations out of line: they share the native
// entry points with Mutex, which needs no frame for a reader list or writer gate.

// A bare `lock`, at `at`, which keeps hold `h`, its mutex's state set: waits until no
// writer is pending or writes, or until the writer that turned it away unlocks, then reads
// beside any other readers. In a simulated world's turns it is a switch point, and a wait
// gives up the turn. A task that holds the mutex already would wait for itself, and panics.
static __attribute__((unused, noinline)) void kova_rwmutex_lock_shared(struct kova_rw_hold *h, const char *at) {
    struct kova_rwmutex *m = h->state;
    struct kova_world *w = kova_lock_turn(at);
    kova_rwmutex_check_held(m, at);
    const uint32_t arrived = __atomic_fetch_add(&m->readers, 1, __ATOMIC_SEQ_CST);
    const int32_t r = kova_rw_count(arrived) + 1;
    // Written only when it changes, so readers outside every world never write the line.
    if (__atomic_load_n(&m->readers_world, __ATOMIC_RELAXED) != w) __atomic_store_n(&m->readers_world, w, __ATOMIC_RELAXED);
    // Above zero and below `KOVA_RW_PENDING` with no writer; 0 or more with one, as many
    // readers as it counts.
    if (r <= 0 || r >= KOVA_RW_PENDING) {
        if (r >= 0) kova_panic("more tasks read a std::ReadWriteMutex at once than it counts", at);
#ifdef KOVA_TASKS_SUSPEND
        kova_rwmutex_read_wait(m, arrived & KOVA_RW_PHASE, w, at);
#else
        kova_rwmutex_take(m, &m->reader_sem, false, w, at);
#endif
    }
    h->task = kova_lock_id(kova_task_now);
    h->next = kova_rw_holds;
    kova_rw_holds = h;
}

// The end of a bare `lock`'s block, by any way out: the last reader that a pending writer
// waits for lets it in, and every task of a world that waits looks again.
static __attribute__((unused, noinline)) void kova_rwmutex_unlock_shared(struct kova_rw_hold *h) {
    struct kova_rwmutex *m = h->state;
    kova_rw_holds = h->next;
    kova_rwmutex_wake_world(m);
    const int32_t n = kova_rw_count(__atomic_load_n(&m->readers, __ATOMIC_RELAXED));
    if ((n == 1 || n == 1 - KOVA_RW_PENDING) && __atomic_load_n(&m->readers_world, __ATOMIC_RELAXED) != NULL) __atomic_store_n(&m->readers_world, NULL, __ATOMIC_RELAXED);
    if (kova_rw_count(__atomic_sub_fetch(&m->readers, 1, __ATOMIC_SEQ_CST)) < 0 && __atomic_sub_fetch(&m->departing, 1, __ATOMIC_SEQ_CST) == 0) kova_sem_give(&m->writer_sem, 1);
}

// A `lock mut`, at `at`: waits for the writers before it, turns new readers away, then
// waits for the readers in their blocks to leave, and holds it alone.
static __attribute__((unused, noinline)) void kova_rwmutex_lock(void *state, const char *at) {
    struct kova_rwmutex *m = state;
    struct kova_world *w = kova_lock_turn(at);
    kova_rwmutex_check_held(m, at);
    uint32_t s = 0;
    if (!__atomic_compare_exchange_n(&m->writer, &s, 1, false, __ATOMIC_ACQUIRE, __ATOMIC_RELAXED)) kova_rwmutex_writer_wait(m, w, at);
    __atomic_store_n(&m->owner, kova_lock_id(kova_task_now), __ATOMIC_RELAXED);
    __atomic_store_n(&m->world, w, __ATOMIC_RELAXED);
    const int32_t r = kova_rw_count(__atomic_fetch_sub(&m->readers, KOVA_RW_PENDING, __ATOMIC_SEQ_CST));
    if (r != 0 && __atomic_add_fetch(&m->departing, r, __ATOMIC_SEQ_CST) != 0) kova_rwmutex_take(m, &m->writer_sem, true, w, at);
}

// The end of a `lock mut`'s block, by any way out: the readers it turned away come in,
// then the next writer, and every task of a world that waits looks again.
static __attribute__((unused, noinline)) void kova_rwmutex_unlock(void *state) {
    struct kova_rwmutex *m = state;
    __atomic_store_n(&m->owner, 0, __ATOMIC_RELAXED);
    __atomic_store_n(&m->world, NULL, __ATOMIC_RELAXED);
    const int32_t r = kova_rw_count(__atomic_add_fetch(&m->readers, KOVA_RW_RELEASE, __ATOMIC_SEQ_CST));
    if (r > 0) {
#ifdef KOVA_TASKS_SUSPEND
        // Every sleeper counts in r. The writer gate stays closed through
        // the wake, so no reader from the next phase can consume it.
        kova_futex_wake(&m->readers, r);
#else
        kova_sem_give(&m->reader_sem, (uint32_t)r);
#endif
    }
    kova_rwmutex_wake_world(m);
    if (__atomic_exchange_n(&m->writer, 0, __ATOMIC_RELEASE) == 2) kova_futex_wake(&m->writer, 1);
}
