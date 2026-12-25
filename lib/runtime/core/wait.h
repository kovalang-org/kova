// Real waits that can be interrupted by a stop. A native thread polls its wake
// fd alongside any fd for the operation, or parks on a word (`kova_sys_address_wait`) for a
// source-only subscription (e.g. a channel). Each wait links to the stops that
// can end it or give it an earlier deadline.
#ifdef KOVA_INTERNAL_IO_EPOLL
struct kova_wait_wake {
    int fd;
    // The dispatcher never acquires a source or registry lock while holding this.
    struct kova_word_lock lock;
    struct kova_waiter *pending;
};

static inline bool kova_wake_is_local(const struct kova_wait_wake *wake);
#endif

struct kova_stop_wait {
    struct kova_waiter *waiter;
    struct kova_stop_wait *next;
    struct kova_stop_wait **link;
};

// Most chains fit in the waiter itself. More links go in nonmoving blocks.
struct kova_wait_links {
    struct kova_wait_links *more;
    size_t used;
    struct kova_stop_wait entries[8];
};

enum { KOVA_NOTE_FD, KOVA_NOTE_IDLE, KOVA_NOTE_PARKED, KOVA_NOTE_READY };

struct kova_waiter {
    // Read, then write end: the same wakeup (`kova_sys_wakeup_new`). Created on demand.
    int fd[2];
    // KOVA_NOTE_FD outside a native source-only subscription. Relaxed throughout: it carries no
    // data, which the source's lock publishes; a publisher reads it under the lock the waiter
    // subscribed under, after the waiter set it IDLE, and the exchange and compare-exchange,
    // in one order on the word, decide whether the waiter sleeps and is woken.
    _Alignas(4) uint32_t note;
    const struct kova_stop *stop;
    struct kova_wait_links links;
#ifdef KOVA_INTERNAL_IO_EPOLL
    struct kova_wait_wake *owner; // NULL for the native thread waiter.
    // Under owner->lock. The source may still hold a subscription after
    // retirement, but a retired wait must never reenter the inbox.
    struct kova_waiter *pending_next;
    struct kova_waiter **pending_link;
    bool active, notified;
#endif
};

KOVA_STATE _Thread_local struct kova_waiter kova_me = {.fd = {-1, -1}};

// Owns the intrusive links. The wait's caller keeps its stop chain alive;
// the publisher holds this lock until it is done with each linked waiter.
// Order: source lock -> registry lock -> worker inbox lock, never the reverse.
KOVA_STATE struct kova_word_lock kova_stop_wait_lock = KOVA_WORD_LOCK_INIT;

#ifdef KOVA_INTERNAL_IO_EPOLL
// The outermost real-I/O group whose workers this thread dispatches on.
// Non-NULL only on those workers, through the group's structured cleanup.
KOVA_STATE _Thread_local struct kova_group *kova_io_group;
static inline void kova_no_native_wait(const char *at) {
    if (kova_io_group != NULL) kova_panic("native wait in the internal epoll slice", at);
}
#else
#define kova_no_native_wait(at) ((void)0)
#endif

// This thread's waiter, its wake fd made at its first fd-based wait.
__attribute__((unused)) static struct kova_waiter *kova_waiter_mine(const char *at) {
    kova_no_native_wait(at);
    struct kova_waiter *me = &kova_me;
    if (me->fd[0] >= 0) return me;
    me->fd[0] = me->fd[1] = kova_sys_wakeup_new();
    if (me->fd[0] < 0) kova_panic("the system can't make another file descriptor for a wait", at);
    return me;
}

// A job of `kova_threads` has ended: its wake fd goes with it.
__attribute__((unused)) static void kova_waiter_close(void) {
    if (kova_me.fd[0] < 0) return;
    kova_sys_wakeup_close(kova_me.fd[0]);
    if (kova_me.fd[1] != kova_me.fd[0]) kova_sys_wakeup_close(kova_me.fd[1]);
    kova_me.fd[0] = kova_me.fd[1] = -1;
}

#ifdef KOVA_INTERNAL_IO_EPOLL
static void kova_wake_unlink(struct kova_waiter *w) {
    if (w->pending_link == NULL) return;
    *w->pending_link = w->pending_next;
    if (w->pending_next != NULL) w->pending_next->pending_link = w->pending_link;
    w->pending_link = NULL;
}

static void kova_wake_retire(struct kova_waiter *w) {
    kova_word_lock_take(&w->owner->lock);
    w->active = false;
    kova_wake_unlink(w);
    kova_word_lock_drop(&w->owner->lock);
}
#endif

// A source notification is sticky; a stop wake asks the owner to recompute
// this wait's reason and deadline. The publisher keeps the wait alive.
static void kova_wake(struct kova_waiter *w, bool source) {
#ifdef KOVA_INTERNAL_IO_EPOLL
    struct kova_wait_wake *owner = w->owner;
    if (owner != NULL) {
        kova_word_lock_take(&owner->lock);
        if (w->active && !w->notified) {
            if (source) w->notified = true;
            if (w->pending_link == NULL) {
                w->pending_next = owner->pending;
                w->pending_link = &owner->pending;
                if (owner->pending != NULL) owner->pending->pending_link = &w->pending_next;
                // A local publisher is already on the worker that drains this inbox.
                else if (!kova_wake_is_local(owner)) kova_sys_wakeup_post(owner->fd);
                owner->pending = w;
            }
        }
        kova_word_lock_drop(&owner->lock);
        return;
    }
#else
    (void)source;
#endif
    // The publisher's lock (source or stop registry) orders transport
    // selection and keeps the word alive while it changes. The word is
    // only a hint; callers read the predicate separately.
    if (__atomic_load_n(&w->note, __ATOMIC_RELAXED) != KOVA_NOTE_FD) {
        // A second notification needs no second syscall. The waiter is
        // asleep in the kernel, so the wake can wait for the lock's release.
        if (__atomic_exchange_n(&w->note, KOVA_NOTE_READY, __ATOMIC_RELAXED) == KOVA_NOTE_PARKED)
            kova_wake_after_drop(&w->note);
        return;
    }
    kova_sys_wakeup_post(w->fd[1]);
}

__attribute__((unused)) static void kova_notify(struct kova_waiter *w) {
    kova_wake(w, true);
}

// The milliseconds `kova_sys_wait` takes to wait until the monotonic clock reads `until`.
static int kova_wait_ms(uint64_t until) {
    if (until == UINT64_MAX) return -1;
    const uint64_t now = kova_sys_monotonic();
    const uint64_t ns = until > now ? until - now : 0;
    const uint64_t ms = ns / 1000000 + (ns % 1000000 != 0);
    return ms > INT32_MAX ? INT32_MAX : (int)ms;
}

// Waits until woken, until the monotonic clock reads `until` (`UINT64_MAX`: no time), or
// until one of the `n` file descriptors of `fds` is ready for its events, their `ready`
// set by the one wait beside the wake fd (at most 7: a child's pipes and its `pidfd`), then
// takes every wake that came. A wake may be stale, so the caller checks again what it waits
// for.
__attribute__((unused)) static void kova_park_fds(struct kova_waiter *me, uint64_t until, struct kova_sys_ready *fds, int n) {
    struct kova_sys_ready p[8] = {{me->fd[0], KOVA_SYS_READ, 0}};
    for (int i = 0; i < n; i++) p[i + 1] = fds[i];
    int ms = kova_wait_ms(until);
    struct kova_cpu_slots *cpu = ms != 0 ? kova_cpu_pause() : NULL;
    // A handoff can take time, especially if it starts a thread. Don't add
    // that time to the deadline by waiting with the old relative timeout.
    if (cpu != NULL && ms > 0) ms = kova_wait_ms(until);
    kova_sys_wait(p, (size_t)n + 1, ms);
    kova_cpu_resume(cpu);
    for (int i = 0; i < n; i++) fds[i].ready = p[i + 1].ready;
    kova_sys_wakeup_drain(me->fd[0]);
}

// `kova_park_fds` with one file descriptor, `fd`, ready for `events` (-1 for none): a
// socket's, or standard input's.
__attribute__((unused)) static void kova_park_fd(struct kova_waiter *me, uint64_t until, int fd, short events) {
    struct kova_sys_ready p = {fd, events, 0};
    kova_park_fds(me, until, &p, fd < 0 ? 0 : 1);
}

__attribute__((unused)) static void kova_park(struct kova_waiter *me, uint64_t until) {
    kova_park_fd(me, until, -1, 0);
}

// A walk can meet the same stop through several paths. With the registry
// locked, a link already added by this registration is still at the head.
// False if the request is already published. Link even during a request
// (-1): it still has to take this lock to notify, so no need to wait for it.
static bool kova_wait_link(struct kova_waiter *me, const struct kova_stop *stop) {
    if (__atomic_load_n(&stop->reason, __ATOMIC_ACQUIRE) > 0) return false;
    struct kova_stop_wait **head = &((struct kova_stop *)stop)->waits;
    if (*head != NULL && (*head)->waiter == me) return true;
    struct kova_wait_links *block = me->links.more != NULL ? me->links.more : &me->links;
    if (block->used == sizeof block->entries / sizeof block->entries[0]) {
        struct kova_wait_links *new = kova_alloc(sizeof *new, "a stop's wait");
        *new = (struct kova_wait_links){.more = me->links.more};
        me->links.more = block = new;
    }
    struct kova_stop_wait *entry = &block->entries[block->used++];
    *entry = (struct kova_stop_wait){.waiter = me, .next = *head, .link = head};
    if (*head != NULL) (*head)->link = &entry->next;
    *head = entry;
    return true;
}

// Follow the same edges as kova_stop_reason/kova_stop_when: the parent
// chain, its groups, and the chains that supply grace cutoffs.
static void kova_wait_link_chain(struct kova_waiter *me, const struct kova_stop *stop) {
    for (; stop != NULL; stop = stop->parent) {
        kova_wait_link(me, stop);
        if (stop->group != NULL) kova_wait_link(me, stop->group);
        if (stop->after != NULL) kova_wait_link_chain(me, stop->after);
    }
}

// A request already published is visible to the reason/deadline reads;
// any later request either finds this registration or the wait has retired.
__attribute__((unused)) static int kova_wait_begin(struct kova_waiter *me, const struct kova_stop *stop) {
    if (stop == NULL) return 0;
    me->stop = stop;
    kova_word_lock_take(&kova_stop_wait_lock);
    kova_wait_link_chain(me, stop);
    kova_word_lock_drop(&kova_stop_wait_lock);
    return kova_stop_reason(stop);
}

__attribute__((unused)) static void kova_wait_end(struct kova_waiter *me) {
    me->stop = NULL;
    if (me->links.used == 0) return;
    kova_word_lock_take(&kova_stop_wait_lock);
    for (struct kova_wait_links *block = &me->links; block != NULL; block = block->more) {
        for (size_t i = 0; i < block->used; i++) {
            struct kova_stop_wait *entry = &block->entries[i];
            *entry->link = entry->next;
            if (entry->next != NULL) entry->next->link = entry->link;
        }
    }
    kova_word_lock_drop(&kova_stop_wait_lock);
    while (me->links.more != NULL) {
        struct kova_wait_links *block = me->links.more;
        me->links.more = block->more;
        free(block);
    }
    me->links.used = 0;
}

// Ends a wait for good: no stop links it, and an epoll waiter never reenters its
// worker's inbox. A second call does nothing.
static void kova_wait_retire(struct kova_waiter *me) {
    kova_wait_end(me);
#ifdef KOVA_INTERNAL_IO_EPOLL
    if (me->owner != NULL) kova_wake_retire(me);
#endif
}

static void kova_park_note(struct kova_waiter *me, uint64_t until) {
    if (until != UINT64_MAX && until <= kova_sys_monotonic()) return;
    // Hand off the CPU slot even if a notification beat us here, just as
    // when the wake fd was already readable. Only the syscall can be skipped.
    struct kova_cpu_slots *cpu = kova_cpu_pause();
    uint32_t idle = KOVA_NOTE_IDLE;
    if (__atomic_compare_exchange_n(&me->note, &idle, KOVA_NOTE_PARKED, false, __ATOMIC_RELAXED, __ATOMIC_RELAXED)) {
        // A notify before kernel entry changes the expected word. The
        // absolute monotonic deadline includes time spent yielding the CPU.
        // On any return, including EINTR or EAGAIN, the caller rechecks.
        const struct kova_sys_c_error saved = kova_sys_c_error();
        kova_sys_address_wait_until(&me->note, KOVA_NOTE_PARKED, until);
        kova_sys_c_error_restore(saved);
    }
    kova_cpu_resume(cpu);
}

// The one source subscription, for both transports. Enter and return with the
// source lock held: the caller checked its predicate under it and checks again
// after this hint (or its stop or deadline). `me`, prepared by its transport so
// that a notification already finds it, is linked to the stops, then published
// in `*subscription` while the lock is released for `park`. A publisher can
// notify between release and park; the notification is sticky, so `park`
// returns at once. The source can reach `me` until the subscription is cleared
// under the lock, and a stop until `me` retires: the threads' park leaves it
// for after, the dispatcher retires an epoll wait before its park returns
// (`park` gives true), and a retired waiter ignores a late notification.
static void kova_park_source(struct kova_word_lock *lock, struct kova_waiter **subscription, struct kova_waiter *me,
                             const struct kova_stop *stop,
                             bool (*park)(struct kova_waiter *, const struct kova_stop *, const char *), const char *at) {
    if (kova_wait_begin(me, stop) == 0) {
        *subscription = me;
        kova_word_lock_drop(lock);
        const bool retired = park(me, stop, at);
        kova_word_lock_take(lock);
        *subscription = NULL;
        if (retired) return;
    }
    kova_wait_retire(me);
}

// The threads' park: on the waiter's word, its CPU slot handed off meanwhile.
static bool kova_park_note_source(struct kova_waiter *me, const struct kova_stop *stop, const char *at) {
    (void)at;
    kova_park_note(me, kova_stop_until(stop));
    return false;
}

#ifdef KOVA_INTERNAL_IO_EPOLL
static void kova_io_park_notified(struct kova_word_lock *lock, struct kova_waiter **subscription, const struct kova_stop *stop, const char *at);
static void kova_io_park_until(int fd, uint32_t interests, unsigned *socket_waits, const struct kova_stop *stop, uint64_t until, const char *at);
#endif

// `kova_park_source` on this thread's transport. For sources and stops only;
// waits involving OS descriptors use the fd path.
__attribute__((unused)) static void kova_park_notified(struct kova_word_lock *lock, struct kova_waiter **subscription, const struct kova_stop *stop, const char *at) {
#ifdef KOVA_INTERNAL_IO_EPOLL
    if (kova_io_group != NULL) {
        kova_io_park_notified(lock, subscription, stop, at);
        return;
    }
#endif
    struct kova_waiter *me = &kova_me;
    // A notification from here on sets the word, not the fd.
    __atomic_store_n(&me->note, KOVA_NOTE_IDLE, __ATOMIC_RELAXED);
    kova_park_source(lock, subscription, me, stop, kova_park_note_source, at);
    // Neither the source nor a stop publisher can still be using the word.
    __atomic_store_n(&me->note, KOVA_NOTE_FD, __ATOMIC_RELAXED);
}

// A source with several concurrent waiters. A key distinguishes predicates
// sharing a lock/list (NULL when the entire source changes together).
struct kova_subscription {
    struct kova_waiter *waiter;
    struct kova_subscription *next;
    struct kova_subscription **link;
    const void *key;
};

__attribute__((unused)) static void kova_park_subscribed(struct kova_word_lock *lock, struct kova_subscription **head, const void *key, const struct kova_stop *stop, const char *at) {
    struct kova_subscription s = {.next = *head, .link = head, .key = key};
    if (s.next != NULL) s.next->link = &s.next;
    *head = &s;
    kova_park_notified(lock, &s.waiter, stop, at);
    *s.link = s.next;
    if (s.next != NULL) s.next->link = s.link;
}

__attribute__((unused)) static void kova_notify_subscribed(struct kova_subscription *head, const void *key) {
    for (struct kova_subscription *s = head; s != NULL; s = s->next) {
        if (s->key == key) kova_notify(s->waiter);
    }
}

// Publish a request once, on w's clock. Wake only dependent waits, including
// those whose grace cutoff needs to be recomputed. Simulated tasks check
// their stops at the world's next switch point instead.
__attribute__((unused)) static void kova_stop_cancel(struct kova_stop *s, int reason, struct kova_world *w) {
    int none = 0;
    if (!__atomic_compare_exchange_n(&s->reason, &none, -1, false, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) return;
    s->clock = w == NULL ? 0 : w->id;
    // The time is read once the -1 is visible: a `kova_stop_reason` that reads its clock first
    // and then misses the -1 must find `at` after its own time (it reads the clock, a fence,
    // then the reasons), or it could give a deadline that a later read gives as this cancel.
    kova_clock_after_stores();
    // Published by the release store of the reason below, and read only after an acquire read
    // of a reason above 0 (`kova_stop_at`), so relaxed.
    __atomic_store_n(&s->at, kova_stop_clock(w), __ATOMIC_RELAXED);
    __atomic_store_n(&s->reason, reason, __ATOMIC_RELEASE);
    kova_word_lock_take(&kova_stop_wait_lock);
    for (struct kova_stop_wait *entry = s->waits; entry != NULL; entry = entry->next)
        kova_wake(entry->waiter, false);
    kova_word_lock_drop(&kova_stop_wait_lock);
}

// `os::sleep(world, stop, ns)` on the real OS, for a capability with a stop: a park until
// the time, or the stop.
__attribute__((unused)) static uint8_t kova_stop_sleep(const struct kova_stop *stop, uint64_t ns, const char *at) {
    const uint64_t now = kova_sys_monotonic();
    const uint64_t until = ns > UINT64_MAX - now ? UINT64_MAX : now + ns;
    struct kova_waiter *me = kova_waiter_mine(at);
    int r = kova_wait_begin(me, stop);
    while (r == 0 && kova_sys_monotonic() < until) {
        // Read again after each wake: an `io.until(stop)`'s time comes with a request.
        const uint64_t deadline = kova_stop_until(stop);
        kova_park(me, deadline < until ? deadline : until);
        r = kova_stop_reason(stop);
    }
    kova_wait_end(me);
    return (uint8_t)r;
}

// A wait on the real OS for file descriptor `fd` to be ready for `events`, as a socket's for
// a connection, bytes or room, or standard input's for bytes: a park on the thread's waiter
// beside the fd, until `stop` stops or its time comes. Gives the stop's reason, else 0 once
// the fd may be ready, or the wake was stale: the caller tries its call again, and does
// its one thing or, stopped, nothing.
__attribute__((unused)) static int kova_wait_fd(int fd, short events, const struct kova_stop *stop, const char *at) {
    struct kova_waiter *me = kova_waiter_mine(at);
    int r = kova_wait_begin(me, stop);
    if (r == 0) {
        kova_park_fd(me, kova_stop_until(stop), fd, events);
        r = kova_stop_reason(stop);
    }
    kova_wait_end(me);
    return r;
}

