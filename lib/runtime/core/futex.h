// A lock on one 32-bit word, Rust's futex mutex: a thread that finds it held sleeps on the
// word, `kova_sys_address_wait`, while the word still reads what it read, and the unlock
// that changes the word wakes it, `kova_sys_address_wake` (`os/sys.h`). A wake may come with
// nothing changed, so the caller reads the word again. `std::Mutex` and `std::ReadWriteMutex`
// (`mutex.h`) wait on such words, and so do the runtime's own locks, `struct kova_word_lock`.

// Spin briefly before sleeping: a short critical section can end sooner than a sleep
// and wake take. With one usable CPU, a woken waiter can preempt the holder, which
// cannot run while the waiter spins. Use the affinity of the first thread that waits.
static int kova_spins(void) {
    static int turns = -1;
    int n = __atomic_load_n(&turns, __ATOMIC_RELAXED);
    if (n < 0) {
        n = kova_sys_cpus() > 1 ? 100 : 0;
        __atomic_store_n(&turns, n, __ATOMIC_RELAXED);
    }
    return n;
}

// Reads a futex lock's word, spinning while it reads "held" with no thread asleep, up to
// `kova_spins()` turns.
static uint32_t kova_word_spin(uint32_t *word) {
    for (int spin = kova_spins();; spin--) {
        const uint32_t s = __atomic_load_n(word, __ATOMIC_RELAXED);
        if (s != 1 || spin <= 0) return s;
        kova_spin();
    }
}

// The runtime's lock for what tasks contend for on their way through a wait: a channel, a
// block's group, the stops' wait registry, a waiter's inbox, the queue of tasks to start, the
// native helpers' queue, the words fibers wait on, the idle threads, a library call's threads,
// the signals' stops, the checking heap. It is no fairer than a default `pthread_mutex_t`: a
// thread that asks as it is freed may take it before one it woke. Unlike musl's, this lock skips
// spinning on one usable CPU, where it delays the holder. In a single-CPU relay benchmark, musl's
// spinning used 30–40% of the relay's CPU time and doubled context switches.
// Zero is unlocked: `KOVA_WORD_LOCK_INIT`, or a zeroed struct.
struct kova_word_lock {
    // 0 free; 1 held; 2 held, and a thread may sleep on it, which the unlock wakes. The lock
    // and unlock order the data: acquire, release.
    uint32_t state;
};

#define KOVA_WORD_LOCK_INIT {0}

static inline void kova_wake_check(void) {
#if defined(KOVA_TRACE) && !defined(KOVA_SYS_THREAD_NEVER_SLEEPS)
    if (kova_locks_held != 0) kova_panic("a thread woken under a runtime lock", kova_caller);
#endif
}

// A task must not carry another task's wake into a sleep or a stack switch.
// Contention on an inner lock is different: its owner needs no notification.
static inline void kova_park_check(void) {
#ifdef KOVA_TRACE
    const struct kova_thread_state *state = kova_state_here();
    bool pending = state->locks_held != 0;
#ifndef KOVA_SYS_THREAD_NEVER_SLEEPS
    pending |= state->wakes.count != 0;
#endif
    if (pending) kova_panic("a task parked before unlock", kova_caller);
#endif
}

// An address wake reads no memory there: after reuse it is at worst a spurious wake.
static void kova_wake_word(void *word) {
    kova_sys_address_wake(word, 1);
}

#ifdef KOVA_SYS_THREAD_NEVER_SLEEPS
// No other thread can run into the lock. An address wake does nothing, and
// posting asks for a later event-loop turn, never a synchronous stack switch.
static void kova_after_drop(void (*send)(void *), void *arg) {
    send(arg);
}

static void kova_post_after_drop(struct kova_sys_wakeup *w) {
    kova_sys_wakeup_post(w); // No descriptor to pin.
}
#else
static void kova_after_drop(void (*send)(void *), void *arg) {
    struct kova_thread_state *state = kova_state_here();
    if (state->locks_held == 0) {
        send(arg);
        return;
    }
    struct kova_pending_wakes *w = &state->wakes;
    struct kova_due due = {send, arg};
    size_t i = w->count++;
    const size_t n = sizeof w->first / sizeof *w->first;
    if (i < n) w->first[i] = due;
    else {
        i -= n;
        if (i == w->capacity) {
#ifdef KOVA_CHECKED_HEAP
            // A service thread can wake the last task before freeing this list.
            if (i == 0) kova_heap_finish_begin();
#endif
            w->capacity = i == 0 ? 8 : 2 * i;
            w->more = kova_resize(w->more, w->capacity, sizeof due, "pending wakes");
        }
        w->more[i] = due;
    }
}

__attribute__((noinline)) static void kova_wakes_flush(struct kova_pending_wakes *w) {
#ifdef KOVA_CPU_FIBERS
    // A stack wake takes the scheduler lock. Its unlock must not send this list again.
    struct kova_pending_wakes pending = *w;
    *w = (struct kova_pending_wakes){0};
    w = &pending;
#endif
    const size_t n = sizeof w->first / sizeof *w->first;
    for (size_t i = 0; i < w->count; i++) {
        struct kova_due due = i < n ? w->first[i] : w->more[i - n];
        due.send(due.arg);
    }
    w->count = 0;
    if (w->more != NULL) {
        free(w->more);
        w->more = NULL;
        w->capacity = 0;
#ifdef KOVA_CHECKED_HEAP
        kova_heap_finish_end();
#endif
    }
}

// A descriptor, unlike an address, must not be reused until the post completes.
// Pin it under the lock that excludes retirement. Only after all subscriptions
// retire can close set the high bit; then only the final poster need wake it.
#define KOVA_CLOSING (UINT32_C(1) << 31)
static void kova_post(void *arg) {
    struct kova_sys_wakeup *w = arg;
    kova_sys_wakeup_post(w);
    if (__atomic_sub_fetch(&w->posts, 1, __ATOMIC_RELEASE) == KOVA_CLOSING)
        kova_sys_address_wake(&w->posts, 1);
}

static void kova_post_after_drop(struct kova_sys_wakeup *w) {
    __atomic_add_fetch(&w->posts, 1, __ATOMIC_RELAXED);
    kova_after_drop(kova_post, w);
}

KOVA_FN void kova_posts_end(struct kova_sys_wakeup *w) {
    kova_park_check(); // A queued post may even be this thread's own.
    if (__atomic_load_n(&w->posts, __ATOMIC_ACQUIRE) == 0) return;
    const struct kova_sys_c_error saved = kova_sys_c_error();
    uint32_t seen = __atomic_or_fetch(&w->posts, KOVA_CLOSING, __ATOMIC_ACQUIRE);
    while (seen != KOVA_CLOSING) {
        kova_sys_address_wait(&w->posts, seen);
        seen = __atomic_load_n(&w->posts, __ATOMIC_ACQUIRE);
    }
    kova_sys_c_error_restore(saved);
}
#endif

// A thread that sleeps has made the word 2 first, and one woken takes the lock as 2, since
// others may sleep still. Leaves `errno` as it found it, as `pthread_mutex_lock` does: the
// futex's EAGAIN or EINTR is no caller's.
__attribute__((noinline)) static void kova_word_lock_wait(struct kova_word_lock *l) {
    uint32_t s = kova_word_spin(&l->state);
    if (s == 0 && __atomic_compare_exchange_n(&l->state, &s, 1, false, __ATOMIC_ACQUIRE, __ATOMIC_RELAXED)) return;
    const struct kova_sys_c_error saved = kova_sys_c_error();
    for (;;) {
        if (s != 2 && __atomic_exchange_n(&l->state, 2, __ATOMIC_ACQUIRE) == 0) break;
#if defined(KOVA_TASKS_SUSPEND) && defined(KOVA_TRACE)
        kova_io_hold_word_wait();
#endif
        kova_sys_address_wait(&l->state, 2);
#if defined(KOVA_TASKS_SUSPEND) && defined(KOVA_TRACE)
        kova_io_hold_word_wait();
#endif
        s = kova_word_spin(&l->state);
    }
    kova_sys_c_error_restore(saved);
}

static inline struct kova_thread_state *kova_word_lock_take(struct kova_word_lock *l) {
    uint32_t s = 0;
    if (!__atomic_compare_exchange_n(&l->state, &s, 1, false, __ATOMIC_ACQUIRE, __ATOMIC_RELAXED)) kova_word_lock_wait(l);
    struct kova_thread_state *state = kova_state_here();
    state->locks_held++;
    return state;
}

static inline void kova_word_unlock(struct kova_word_lock *l, struct kova_thread_state *state) {
    state->locks_held--;
    // A lock sleeper takes this word first, not an outer lock. Let it contend
    // immediately, even on a nested unlock (including the checking allocator).
    if (__atomic_exchange_n(&l->state, 0, __ATOMIC_RELEASE) == 2) kova_sys_address_release(&l->state, 1);
}

static inline void kova_word_lock_release_on(struct kova_word_lock *l, struct kova_thread_state *state) {
    kova_word_unlock(l, state);
#ifndef KOVA_SYS_THREAD_NEVER_SLEEPS
    if (state->wakes.count != 0 && state->locks_held == 0) kova_wakes_flush(&state->wakes);
#endif
}

// A test that defines KOVA_WORD_LOCK_DROP observes each unlock and calls
// kova_word_lock_release to perform it.
KOVA_FN void kova_word_lock_release(struct kova_word_lock *l) {
    kova_word_lock_release_on(l, kova_state_here());
}

// A leaf critical section can reuse the lookup from take. A park drops
// the lock and can resume elsewhere: use the ordinary drop in that case.
static inline void kova_word_lock_drop_on(struct kova_word_lock *l, struct kova_thread_state *state) {
#ifdef KOVA_WORD_LOCK_DROP
    (void)state;
    KOVA_WORD_LOCK_DROP(l);
#else
    kova_word_lock_release_on(l, state);
#endif
}

static inline void kova_word_lock_drop(struct kova_word_lock *l) {
    kova_word_lock_drop_on(l, kova_state_here());
}

// What one thread at a time sleeps on until another hands it something: an idle thread its next
// job, a task of a simulated world its turn, a suspended stack its CPU slot, a library call's
// host the end of a thread it started. It is kept until taken, so a give that comes before the
// take isn't lost, and two before one take count once. A taker that several threads give to
// checks what it waits for again after each take, as those gives may be of something it has
// already seen. Zero is empty. No `kova_word_lock` is held across a take.
//
// On an OS whose only thread may not sleep, a `kova_word_lock` never does: nobody holds one
// while its task waits, so the thread always finds it free. `kova_baton_take` sleeps unless the
// give came first: there a task that would call it has to be suspended instead.
struct kova_baton {
    // 0 empty, 1 given, 2 empty with its taker asleep, or about to be.
    _Alignas(4) uint32_t state;
};

// Everything the giver wrote before this, the taker reads after its take (release, acquire).
// The exchange is the giver's last access: once it is made the taker may free the baton, which
// the wake allows, reading no memory there.
static inline void kova_baton_give(struct kova_baton *b) {
    if (__atomic_exchange_n(&b->state, 1, __ATOMIC_RELEASE) == 2) kova_after_drop(kova_wake_word, &b->state);
}

// A give before the 2 makes the compare-exchange fail; one after it changes the word, so the
// wait returns at once, or wakes it. The 2 orders nothing: relaxed. The last exchange reads the
// latest give, and with it all that every give before it published, as each is an exchange too.
static void kova_baton_take(struct kova_baton *b) {
    kova_park_check();
    uint32_t s = 0;
    if (__atomic_compare_exchange_n(&b->state, &s, 2, false, __ATOMIC_RELAXED, __ATOMIC_RELAXED)) {
        const struct kova_sys_c_error saved = kova_sys_c_error();
        do kova_sys_address_wait(&b->state, 2);
        while (__atomic_load_n(&b->state, __ATOMIC_RELAXED) == 2);
        kova_sys_c_error_restore(saved);
    }
    __atomic_exchange_n(&b->state, 0, __ATOMIC_ACQUIRE);
}

// Takes back a give that its taker hasn't taken: false once it has. Only for a baton with one giver
// at a time and a taker in `kova_baton_take_kept`, which then sleeps on, or goes to sleep.
// Relaxed: the giver's release stays at the head of whatever the next give publishes.
__attribute__((unused)) static bool kova_baton_take_back(struct kova_baton *b) {
    uint32_t s = 1;
    return __atomic_compare_exchange_n(&b->state, &s, 0, false, __ATOMIC_RELAXED, __ATOMIC_RELAXED);
}

// `kova_baton_take` where a give may be taken back: only the exchange from 1 to 0 takes it.
__attribute__((unused)) static void kova_baton_take_kept(struct kova_baton *b) {
    kova_park_check();
    const struct kova_sys_c_error saved = kova_sys_c_error();
    for (;;) {
        uint32_t s = 1;
        if (__atomic_compare_exchange_n(&b->state, &s, 0, false, __ATOMIC_ACQUIRE, __ATOMIC_RELAXED)) break;
        // Empty: say that it sleeps, unless a give comes first.
        if (s == 0 && !__atomic_compare_exchange_n(&b->state, &s, 2, false, __ATOMIC_RELAXED, __ATOMIC_RELAXED)) continue;
        kova_sys_address_wait(&b->state, 2);
    }
    kova_sys_c_error_restore(saved);
}
