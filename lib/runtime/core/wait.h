// Real waits that can be interrupted by a stop. A native thread waits on its wakeup beside
// what the operation waits for (`kova_sys_wait`), or parks on a word (`kova_sys_address_wait`)
// for a source-only subscription (e.g. a channel). Each wait links to the stops that
// can end it or give it an earlier deadline.
#ifdef KOVA_TASKS_SUSPEND
// A worker's inbox: the waits a wake has reached, newest first, for the worker to empty.
struct kova_wait_wake {
    struct kova_sys_wakeup wakeup;
    // The dispatcher never acquires a source or registry lock while holding this.
    struct kova_word_lock lock;
    struct kova_waiter *pending;
};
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
#ifdef KOVA_CPU_FIBERS
    struct kova_stop_wait entries[4];
#else
    struct kova_stop_wait entries[8];
#endif
};

enum { KOVA_NOTE_WAKEUP, KOVA_NOTE_IDLE, KOVA_NOTE_PARKED, KOVA_NOTE_READY };

struct kova_waiter {
    // Made at the first wait that needs it.
    struct kova_sys_wakeup wakeup;
    // KOVA_NOTE_WAKEUP outside a native source-only subscription. Relaxed for a native thread: it carries no
    // data, which the source's lock publishes; a publisher reads it under the lock the waiter
    // subscribed under, after the waiter set it IDLE, and the exchange and compare-exchange,
    // in one order on the word, decide whether the waiter sleeps and is woken.
    _Alignas(4) uint32_t note;
    const struct kova_stop *stop;
    struct kova_wait_links links;
#ifdef KOVA_CPU_FIBERS
    // A movable stack also publishes its saved frames through note.
    struct kova_cpu_stack *stack;
#endif
#if defined(KOVA_TASKS_SUSPEND) && !defined(KOVA_CPU_FIBERS)
    struct kova_wait_wake *owner; // NULL for the native thread waiter.
    // Under owner->lock. The source may still hold a subscription after
    // retirement, but a retired wait must never reenter the inbox.
    struct kova_waiter *pending_next;
    struct kova_waiter **pending_link;
    bool active, notified;
#endif
};

KOVA_LOCAL(struct kova_waiter, kova_me)
#define kova_me (*kova_me_here())

// Owns the intrusive links. The wait's caller keeps its stop chain alive;
// the publisher holds this lock until it is done with each linked waiter.
// Order: source lock -> registry lock -> worker inbox lock, never the reverse.
KOVA_STATE struct kova_word_lock kova_stop_wait_lock = KOVA_WORD_LOCK_INIT;

#ifdef KOVA_TASKS_SUSPEND
// Non-NULL in an I/O place, through the group's structured cleanup.
// The opener recognizes its outer group by address; other stacks only
// need the marker. A transport that always suspends sets it once.
#ifdef KOVA_SYS_THREAD_NEVER_SLEEPS
// Every wait does, which the C compiler knows: a program has nothing of a thread's own waits.
static struct kova_group *const kova_io_group = (struct kova_group *)-1;
#else
#define kova_io_group (kova_state_here()->io_group)
#endif
static inline void kova_no_native_wait(const char *at) {
    if (kova_io_group != NULL) kova_panic("a thread's own wait where tasks suspend", at);
}
#else
#define kova_no_native_wait(at) ((void)0)
#endif

// This thread's waiter, its wakeup made.
__attribute__((unused)) static struct kova_waiter *kova_waiter_mine(const char *at) {
    kova_no_native_wait(at);
    struct kova_waiter *me = &kova_me;
    if (kova_sys_wakeup_open(&me->wakeup) != 0) kova_panic("the system can't make another file descriptor for a wait", at);
    return me;
}

// A job of `kova_threads` has ended: its wakeup goes with it.
__attribute__((unused)) static void kova_waiter_close(void) {
    kova_sys_wakeup_close(&kova_me.wakeup);
}

#if defined(KOVA_TASKS_SUSPEND) && !defined(KOVA_CPU_FIBERS)
static void kova_wake_unlink(struct kova_waiter *w) {
    if (w->pending_link == NULL) return;
    *w->pending_link = w->pending_next;
    if (w->pending_next != NULL) w->pending_next->pending_link = w->pending_link;
    w->pending_link = NULL;
}

static void kova_wake_retire(struct kova_waiter *w) {
    struct kova_thread_state *state = kova_word_lock_take(&w->owner->lock);
    w->active = false;
    kova_wake_unlink(w);
    kova_word_lock_drop_on(&w->owner->lock, state);
}
#endif

// A source notification is sticky; a stop wake asks the owner to recompute
// this wait's reason and deadline. The publisher holds the lock (a source's or
// the stop registry's) that the wait must take before it ends, so the waiter,
// its worker and its wakeup outlive the link. A queued post pins only the
// wakeup. Publish every change before linking, for the waiter to find.
//
// Link, then post. A worker takes its wakeup's posts, empties its inbox, and
// sleeps only when it finds nothing. Whatever the publisher does between two
// of those steps, a link is found:
//
//   take, link, post, empty     found; the post ends the next sleep at once, for nothing
//   take, link, empty, post     the same: found before its post
//   take, empty, link, post     the post ends the sleep, and the next pass finds it
//
// The other order loses one: post, take, empty, link, and the worker sleeps on
// a linked waiter with no post to come. The inbox's lock hides that where the
// worker is another thread, not where a post reaches the worker's own loop.
//
// Only the link that finds the inbox empty posts. Of two publishers, the second
// finds the first's link, whose post is made or queued; or
// a local publisher's link, made on the worker itself, which empties the inbox
// again before it sleeps. A stop and a source at once make one link: `notified`
// stays, and a stop after it adds nothing. A deadline that comes first retires the
// wait, which unlinks it under this lock: a wake then does nothing, and a post
// already made costs the worker one pass that finds nothing.
#ifdef KOVA_CPU_FIBERS
#define kova_cpu_on (kova_state_here()->cpu_on)
static bool kova_cpu_can_park(void);
static void kova_cpu_wake_stack(void *stack);
static bool kova_cpu_park_notified(struct kova_word_lock *lock, struct kova_waiter **subscription, const struct kova_stop *stop, const char *at);
#endif
static void kova_wake(struct kova_waiter *w, bool source) {
#ifdef KOVA_CPU_FIBERS
    if (w->stack != NULL) {
        // Acquire the saved frames before publishing them to another thread.
        if (__atomic_exchange_n(&w->note, KOVA_NOTE_READY, __ATOMIC_ACQ_REL) == KOVA_NOTE_PARKED)
            kova_after_drop(kova_cpu_wake_stack, w->stack);
        return;
    }
#endif
#if defined(KOVA_TASKS_SUSPEND) && !defined(KOVA_CPU_FIBERS)
    struct kova_wait_wake *owner = w->owner;
    if (owner != NULL) {
        struct kova_thread_state *state = kova_word_lock_take(&owner->lock);
        if (w->active && !w->notified) {
            if (source) w->notified = true;
            if (w->pending_link == NULL) {
                const bool first = owner->pending == NULL;
                w->pending_next = owner->pending;
                w->pending_link = &owner->pending;
                if (!first) owner->pending->pending_link = &w->pending_next;
                owner->pending = w;
                // A local publisher is already on the worker that drains this inbox.
                if (first && !kova_wake_is_local(owner)) kova_post_after_drop(&owner->wakeup);
            }
        }
        kova_word_lock_drop_on(&owner->lock, state);
        return;
    }
#else
    (void)source;
#endif
    // The publisher's lock (source or stop registry) orders transport
    // selection and keeps the word alive while it changes. The word is
    // only a hint; callers read the predicate separately.
    if (__atomic_load_n(&w->note, __ATOMIC_RELAXED) != KOVA_NOTE_WAKEUP) {
        // A second notification needs no second syscall. The waiter is
        // asleep in the kernel, so the wake can wait for the lock's release.
        if (__atomic_exchange_n(&w->note, KOVA_NOTE_READY, __ATOMIC_RELAXED) == KOVA_NOTE_PARKED)
            kova_after_drop(kova_wake_word, &w->note);
        return;
    }
    // A thread's own wait. It takes the posts that ended its sleep, then reads its stop,
    // which the publisher changed before the post: a post it took has its change to show,
    // and one made since ends the next sleep, in this wait or, stale by then, a later one.
    kova_post_after_drop(&w->wakeup);
}

__attribute__((unused)) static void kova_notify(struct kova_waiter *w) {
    kova_wake(w, true);
}

// Waits until woken, until one of the `n` things in `on` may be ready (`kova_sys_wait`), or until
// the monotonic clock reads `until` (`UINT64_MAX`: no time), its CPU slot handed off meanwhile;
// the time that takes counts. A wake may be stale, so the caller checks again what it waits for.
// `me` NULL: a wait that only the time ends, `n` 0.
__attribute__((unused)) static void kova_park_on(struct kova_waiter *me, const struct kova_sys_ready *on, size_t n, uint64_t until) {
    kova_park_check();
    struct kova_cpu_slots *cpu = kova_cpu_pause();
    kova_sys_wait(me == NULL ? NULL : &me->wakeup, on, n, until);
    kova_cpu_resume(cpu);
}

__attribute__((unused)) static void kova_park(struct kova_waiter *me, uint64_t until) {
    kova_park_on(me, NULL, 0, until);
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
    struct kova_thread_state *state = kova_word_lock_take(&kova_stop_wait_lock);
    kova_wait_link_chain(me, stop);
    kova_word_lock_drop_on(&kova_stop_wait_lock, state);
    return kova_stop_reason(stop);
}

__attribute__((unused)) static void kova_wait_end(struct kova_waiter *me) {
    me->stop = NULL;
    if (me->links.used == 0) return;
    struct kova_thread_state *state = kova_word_lock_take(&kova_stop_wait_lock);
    for (struct kova_wait_links *block = &me->links; block != NULL; block = block->more) {
        for (size_t i = 0; i < block->used; i++) {
            struct kova_stop_wait *entry = &block->entries[i];
            *entry->link = entry->next;
            if (entry->next != NULL) entry->next->link = entry->link;
        }
    }
    kova_word_lock_drop_on(&kova_stop_wait_lock, state);
    while (me->links.more != NULL) {
        struct kova_wait_links *block = me->links.more;
        me->links.more = block->more;
        free(block);
    }
    me->links.used = 0;
}

// Ends a wait for good: no stop links it, and a suspended task's waiter never reenters its
// worker's inbox. A second call does nothing.
static void kova_wait_retire(struct kova_waiter *me) {
    kova_wait_end(me);
#if defined(KOVA_TASKS_SUSPEND) && !defined(KOVA_CPU_FIBERS)
    if (me->owner != NULL) kova_wake_retire(me);
#endif
}

static void kova_park_note(struct kova_waiter *me, uint64_t until) {
    kova_park_check();
    if (until != UINT64_MAX && until <= kova_sys_monotonic()) return;
    // Hand off the CPU slot even if a notification beat us here, just as
    // when the wakeup was already posted. Only the syscall can be skipped.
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
// for after, the dispatcher retires a suspended task's before its park returns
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

// `kova_park_source` on this thread's transport. For sources and stops only;
// waits for the OS go through `kova_wait_on`.
__attribute__((unused)) static void kova_park_thread(struct kova_word_lock *lock, struct kova_waiter **subscription, const struct kova_stop *stop, const char *at) {
    struct kova_waiter *me = &kova_me;
    // A notification from here on sets the word, not the wakeup.
    __atomic_store_n(&me->note, KOVA_NOTE_IDLE, __ATOMIC_RELAXED);
    kova_park_source(lock, subscription, me, stop, kova_park_note_source, at);
    // Neither the source nor a stop publisher can still be using the word.
    __atomic_store_n(&me->note, KOVA_NOTE_WAKEUP, __ATOMIC_RELAXED);
}

__attribute__((unused)) static void kova_park_notified(struct kova_word_lock *lock, struct kova_waiter **subscription, const struct kova_stop *stop, const char *at) {
#ifdef KOVA_TASKS_SUSPEND
    if (kova_io_group != NULL) {
        kova_io_park_notified(lock, subscription, stop, at);
        return;
    }
#endif
#ifdef KOVA_CPU_FIBERS
    if (kova_cpu_park_notified(lock, subscription, stop, at)) return;
#endif
    kova_park_thread(lock, subscription, stop, at);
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
    struct kova_thread_state *state = kova_word_lock_take(&kova_stop_wait_lock);
    for (struct kova_stop_wait *entry = s->waits; entry != NULL; entry = entry->next)
        kova_wake(entry->waiter, false);
    kova_word_lock_drop_on(&kova_stop_wait_lock, state);
}

// `os::sleep(world, stop, ns)` on the real OS: a park until the time, or the stop. Without a stop
// nothing else can end it, so it needs no wakeup, which a system may have none left to give.
__attribute__((unused)) static uint8_t kova_stop_sleep(const struct kova_stop *stop, uint64_t ns, const char *at) {
    const uint64_t now = kova_sys_monotonic();
    const uint64_t until = ns > UINT64_MAX - now ? UINT64_MAX : now + ns;
    struct kova_waiter *me = stop == NULL ? NULL : kova_waiter_mine(at);
    int r = kova_wait_begin(me, stop);
    while (r == 0 && kova_sys_monotonic() < until) {
        // Read again after each wake: an `io.until(stop)`'s time comes with a request.
        const uint64_t deadline = kova_stop_until(stop);
        kova_park(me, deadline < until ? deadline : until);
        r = kova_stop_reason(stop);
    }
    if (me != NULL) kova_wait_end(me);
    return (uint8_t)r;
}

// A wait on the real OS for one of the `n` things in `on`, as a socket for a connection, bytes
// or room, or standard input for bytes: a park on the thread's waiter beside them, until `stop`
// stops or its time comes. Gives the stop's reason, else 0 once one may be ready, or the wake
// was stale: the caller tries its call again, and does its one thing or, stopped, nothing.
__attribute__((unused)) static int kova_wait_on(const struct kova_sys_ready *on, size_t n, const struct kova_stop *stop, const char *at) {
    struct kova_waiter *me = kova_waiter_mine(at);
    int r = kova_wait_begin(me, stop);
    if (r == 0) {
        kova_park_on(me, on, n, kova_stop_until(stop));
        r = kova_stop_reason(stop);
    }
    kova_wait_end(me);
    return r;
}

// `os::js_wait()`: only after a call that gave something to wait for, so never where none can.
KOVA_RT uint8_t kova_os_js_wait(uint64_t *place, void *stop, const char *at) {
    (void)at;
#ifdef KOVA_SYS_JS_CALL
    kova_sys_js_wait(place, stop, at);
#else
    (void)place;
#endif
    return (uint8_t)kova_stop_reason(stop);
}
