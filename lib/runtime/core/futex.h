// A lock on one 32-bit word, Rust's futex mutex: a thread that finds it held sleeps on the
// word, `kova_sys_address_wait`, while the word still reads what it read, and the unlock
// that changes the word wakes it, `kova_sys_address_wake` (`os/sys.h`). A wake may come with
// nothing changed, so the caller reads the word again. `std::Mutex` and `std::ReadWriteMutex`
// (`mutex.h`) wait on such words, and so do the runtime's own locks, `struct kova_word_lock`.

// Defined by `group.h`, which comes after.
static size_t kova_read_cpu_count(pid_t tid);

// Spin briefly before sleeping: a short critical section can end sooner than a sleep
// and wake take. With one usable CPU, a woken waiter can preempt the holder, which
// cannot run while the waiter spins. Use the affinity of the first thread that waits.
static int kova_spins(void) {
    static int turns = -1;
    int n = __atomic_load_n(&turns, __ATOMIC_RELAXED);
    if (n < 0) {
        n = kova_read_cpu_count(0) > 1 ? 100 : 0;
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
// block's group, the stops' wait registry, a waiter's inbox, the epoll workers' queue, the
// native helpers' queue, the words fibers wait on, the idle threads, a library call's threads,
// the signals' stops. It is no fairer than a default `pthread_mutex_t`: a thread that asks as
// it is freed may take it before one it woke. Unlike musl's, this lock skips spinning on one
// usable CPU, where it delays the holder. In a single-CPU relay benchmark, musl's spinning used
// 30–40% of the relay's CPU time and doubled context switches.
// Zero is unlocked: `KOVA_WORD_LOCK_INIT`, or a zeroed struct.
struct kova_word_lock {
    // 0 free; 1 held; 2 held, and a thread may sleep on it, which the unlock wakes. The lock
    // and unlock order the data: acquire, release.
    uint32_t state;
};

#define KOVA_WORD_LOCK_INIT {0}

#if defined(KOVA_INTERNAL_IO_EPOLL) && defined(KOVA_TRACE)
static void kova_io_hold_word_wait(void);
#endif

// A wake that a publisher decides under a runtime lock but makes after releasing it
// (`kova_wake_after_drop`), with one usable CPU. There, a wake made under the lock runs
// the woken thread at once on the publisher's CPU, which then finds the lock still held
// and sleeps again: two more context switches for one notification. With more CPUs
// the woken thread spins for the lock instead (`kova_spins`), and the publisher's
// changes meanwhile are ones it then finds: in a file-counting pipeline with four
// workers, deferring the wake made its producer park on a full channel almost four
// times as often. A few per thread; past that, wake at once.
KOVA_STATE _Thread_local uint32_t *kova_wakes_due[4];
KOVA_STATE _Thread_local unsigned kova_wakes_due_count;

// A wake reads no memory at its address (`os/sys.h`), so the word may be gone by now: at worst
// a later wait at its address wakes spuriously, which every sleeper on a word, ours and the C
// library's, already rechecks.
static void kova_wakes_flush(void) {
    for (unsigned i = 0; i < kova_wakes_due_count; i++) kova_sys_address_wake(kova_wakes_due[i], 1);
    kova_wakes_due_count = 0;
}

// Only under a `kova_word_lock` that this thread releases next with `kova_word_lock_drop`.
static void kova_wake_after_drop(uint32_t *word) {
    if (kova_spins() != 0 || kova_wakes_due_count == sizeof kova_wakes_due / sizeof kova_wakes_due[0]) {
        kova_sys_address_wake(word, 1);
        return;
    }
    kova_wakes_due[kova_wakes_due_count++] = word;
}

// A thread that sleeps has made the word 2 first, and one woken takes the lock as 2, since
// others may sleep still. Leaves `errno` as it found it, as `pthread_mutex_lock` does: the
// futex's EAGAIN or EINTR is no caller's.
__attribute__((noinline)) static void kova_word_lock_wait(struct kova_word_lock *l) {
    uint32_t s = kova_word_spin(&l->state);
    if (s == 0 && __atomic_compare_exchange_n(&l->state, &s, 1, false, __ATOMIC_ACQUIRE, __ATOMIC_RELAXED)) return;
    const struct kova_sys_c_error saved = kova_sys_c_error();
    // Don't hold back a wake decided under another lock while this thread sleeps.
    if (kova_wakes_due_count != 0) kova_wakes_flush();
    for (;;) {
        if (s != 2 && __atomic_exchange_n(&l->state, 2, __ATOMIC_ACQUIRE) == 0) break;
#if defined(KOVA_INTERNAL_IO_EPOLL) && defined(KOVA_TRACE)
        kova_io_hold_word_wait();
#endif
        kova_sys_address_wait(&l->state, 2);
#if defined(KOVA_INTERNAL_IO_EPOLL) && defined(KOVA_TRACE)
        kova_io_hold_word_wait();
#endif
        s = kova_word_spin(&l->state);
    }
    kova_sys_c_error_restore(saved);
}

static inline void kova_word_lock_take(struct kova_word_lock *l) {
    uint32_t s = 0;
    if (!__atomic_compare_exchange_n(&l->state, &s, 1, false, __ATOMIC_ACQUIRE, __ATOMIC_RELAXED)) kova_word_lock_wait(l);
}

static inline void kova_word_lock_release(struct kova_word_lock *l) {
    if (__atomic_exchange_n(&l->state, 0, __ATOMIC_RELEASE) == 2) kova_sys_address_wake(&l->state, 1);
}

// A test that includes the runtime source can define `KOVA_WORD_LOCK_DROP(l)` first to
// observe an unlock: the hook calls
// `kova_word_lock_release(l)` and does what it checks before or after.
#ifndef KOVA_WORD_LOCK_DROP
#define KOVA_WORD_LOCK_DROP(l) kova_word_lock_release(l)
#endif

static inline void kova_word_lock_drop(struct kova_word_lock *l) {
    KOVA_WORD_LOCK_DROP(l);
    if (kova_wakes_due_count != 0) kova_wakes_flush();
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
    if (__atomic_exchange_n(&b->state, 1, __ATOMIC_RELEASE) == 2) kova_sys_address_wake(&b->state, 1);
}

// A give before the 2 makes the compare-exchange fail; one after it changes the word, so the
// wait returns at once, or wakes it. The 2 orders nothing: relaxed. The last exchange reads the
// latest give, and with it all that every give before it published, as each is an exchange too.
static void kova_baton_take(struct kova_baton *b) {
    uint32_t s = 0;
    if (__atomic_compare_exchange_n(&b->state, &s, 2, false, __ATOMIC_RELAXED, __ATOMIC_RELAXED)) {
        const struct kova_sys_c_error saved = kova_sys_c_error();
        do kova_sys_address_wait(&b->state, 2);
        while (__atomic_load_n(&b->state, __ATOMIC_RELAXED) == 2);
        kova_sys_c_error_restore(saved);
    }
    __atomic_exchange_n(&b->state, 0, __ATOMIC_ACQUIRE);
}
