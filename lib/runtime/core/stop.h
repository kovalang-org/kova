// Task runtime: stops, groups, channels and locks.
// A taskgroup uses the `start` method of its capability: real `Io` tasks run on their
// own threads by default, or as fibers in an epoll group; `Cpu` tasks run in a pool.
// On a `testing::World`, tasks have their own threads and run in seeded turns.
// A task's record, `struct kova_task`, is the prelude's.

// A `std` capability holds pointers to its world and stop. The startup capability's
// pointers are both NULL: it uses the real OS and has no limit or stop.
// A capability on a `spawn` line reaches its task narrowed by the group (`kova_narrow`): a copy
// of it whose stop is a new one, in the task's record, that stops with the one it had and
// with its group's. So cancellation passes down, through a task's `io` to the tasks of a
// group it opens, and a stopped capability stays stopped.
//
// A narrowed `io` (`std::Io`) has a stop of its own, on the heap, whose parent is
// the stop of the `io` it narrows. `io.within(d)`'s (`os::deadline`) stops by itself at a
// time, `until`, on the clock of its world; `io.until(stop)`'s (`os::until`) when a
// `std::Stop` happens. A `std::Stop` is a stop too, with no parent, that its `request`
// cancels (`os::stop_request`), and `stop.after(d)` one that happens `d` after another does
// (`os::stop_after`). Nothing marks a narrowed stop stopped: a stop reads its chain, and a
// wait waits until the earliest time on it (`kova_stop_until`). A stop's reason is the first in
// time on its chain, so it stays: a cancel keeps the time it came at.
struct kova_stop {
    // Why it was cancelled, the `std::IoError` code (`std::os`'s `stopped`): 0 while it
    // runs, -1 while the cancel writes `at`. Set once.
    int reason;
    // The time it was cancelled at, on the clock `clock` names.
    uint64_t at;
    // The `id` of the world whose clock `at` is on, 0 for the real OS's, written with `at`
    // before the reason: a `std::Stop`'s is the world it was requested in
    // (`kova_stop_requester`). An id, not an address: a stop can outlive that world, and a
    // world made after it is dropped may take its address.
    uint64_t clock;
    // A deadline's time, on its world's clock; `UINT64_MAX` for none.
    uint64_t until;
    // The world whose clock `until` is on and whose clock `kova_stop_reason` reads, NULL
    // for the real OS's: a capability's stop, which never outlives its world. NULL for a
    // `std::Stop`, which has no world.
    struct kova_world *world;
    // The stop of the capability it was narrowed from, and its block's; NULL for a block's
    // own, which only its block stops, and for a `std::Stop`.
    const struct kova_stop *parent;
    const struct kova_stop *group;
    // It happens `grace` nanoseconds after `after` happens (`kova_stop_due`): an
    // `io.until(stop)`'s, `grace` 0, and a `stop.after(d)`'s; NULL for any other.
    const struct kova_stop *after;
    uint64_t grace;
    // The reason it gives once its time has come: `KOVA_TIMED_OUT` for `io.within(d)`'s,
    // `KOVA_CANCELLED` for one that waits for a `std::Stop`.
    int due;
    // A `std::Stop`'s: the `id` of the world it was made in (`kova_stop_requester`), 0 for none.
    // One made elsewhere may be requested outside that world's turns (`kova_sim_await_request`).
    uint64_t made;
    // On the heap: how many hold its address, a `std::Stop`, a narrowed `io`, and the stops
    // made from it (`kova_stop_hold`); 0 for one in a task's record or a group, which outlives
    // what is made from it (the compiler checks it).
    int refs;
    // A `std::Stop.on`'s: the signals it lists, bit `n - 1` for the one numbered `n`, held
    // while it exists and hasn't happened (`kova_signals`); 0 for any other stop.
    uint64_t held;
    // A `std::Stop.on`'s of a simulated world: the child whose signals it holds, its
    // `struct kova_sim_proc` (`sim.h`); NULL for the world's own, and on the real OS.
    const void *proc;
    // Waits whose reason or deadline can change when this stop is requested.
    struct kova_stop_wait *waits;
};

// The reasons `std::IoError.Cancelled` and `TimedOut` give, as `std::os`'s `stopped` gives
// them (`IoError.of`).
#define KOVA_CANCELLED 10
#define KOVA_TIMED_OUT 11

// The real OS's monotonic clock, in nanoseconds.
__attribute__((unused)) static uint64_t kova_mono(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (uint64_t)now.tv_sec * 1000000000u + (uint64_t)now.tv_nsec;
}

// The time on world `w`'s clock: the real OS's for NULL, else its fake one, which only the
// task whose turn it is reads.
static uint64_t kova_stop_clock(const struct kova_world *w) {
    return w == NULL ? kova_mono() : w->clock;
}

static uint64_t kova_stop_when(const struct kova_stop *s, const struct kova_world *w);

// The time stop `x` stops by itself, on world `w`'s clock: its deadline, `until`, or `grace`
// after its `after` happens; `UINT64_MAX` for none yet.
static uint64_t kova_stop_due(const struct kova_stop *x, const struct kova_world *w) {
    if (x->after == NULL) return x->until;
    const uint64_t from = kova_stop_when(x->after, w);
    if (from == UINT64_MAX) return UINT64_MAX;
    return x->grace >= UINT64_MAX - 1 - from ? UINT64_MAX - 1 : from + x->grace;
}

// The time `x`, which has stopped, was cancelled at, on world `w`'s clock. A `std::Stop`
// requested on another clock, outside `w`'s turns, counts as requested at that clock's
// start, 0 (provisional): on a simulated world `stop.after(d)` then counts from 0, and on
// the real OS's clock it has passed. A world dropped since is another clock too.
static uint64_t kova_stop_at(const struct kova_stop *x, const struct kova_world *w) {
    if (x->clock != (w == NULL ? 0 : w->id)) return 0;
    // After `kova_stop_cancelled`'s acquire read of the reason that `kova_stop_cancel` stored
    // with release after `at`.
    return __atomic_load_n(&x->at, __ATOMIC_RELAXED);
}

// The reason `x` was cancelled with, waiting for one halfway written (-1, `kova_stop_cancel`);
// 0 while it wasn't.
static int kova_stop_cancelled(const struct kova_stop *x) {
    int r;
    while ((r = __atomic_load_n(&x->reason, __ATOMIC_ACQUIRE)) < 0) sched_yield();
    return r;
}

// When `s` stops, or stopped, on world `w`'s clock: the first of the cancels on its chain
// and of its deadlines, passed or to come; `UINT64_MAX` while neither is known.
static uint64_t kova_stop_when(const struct kova_stop *s, const struct kova_world *w) {
    uint64_t first = UINT64_MAX;
    for (; s != NULL; s = s->parent) {
        const uint64_t due = kova_stop_due(s, w);
        if (due < first) first = due;
        for (const struct kova_stop *x = s; x != NULL; x = x == s ? s->group : NULL) {
            if (kova_stop_cancelled(x) == 0) continue;
            const uint64_t at = kova_stop_at(x, w);
            if (at < first) first = at;
        }
    }
    return first;
}

// Why `s` has stopped: of the cancels and the deadlines passed on its chain, the first in
// time, a deadline before a cancel at the same time (the clock reached it first); 0 while it
// runs, as NULL always does. Once given, a reason stays, on every thread: the clock is read
// before any cancel is, so a cancel that the reads miss reads its time after `now`, and one
// halfway written (-1, `kova_stop_cancel`) is waited for. Only the earliest deadline can be
// first: the deadlines of one chain are on its world's clock.
__attribute__((unused)) static int kova_stop_reason(const struct kova_stop *s) {
    if (s == NULL) return 0;
    const struct kova_world *w = s->world;
    const struct kova_stop *deadline = NULL;
    uint64_t due = UINT64_MAX, now = 0;
    bool read_clock = false;
    for (const struct kova_stop *x = s; x != NULL; x = x->parent) {
        if (x->after == NULL && x->until == UINT64_MAX) continue;
        if (!read_clock) {
            // A request can set an earlier grace cutoff. Sample time before
            // reading those requests too, not just the direct cancellations.
            now = kova_stop_clock(w);
            // Linux's clock read orders as a load does (x86-64: a time stamp counter read after
            // `lfence` or by `rdtscp`, which the kernel treats as a load; arm64: a load that
            // depends on the counter), so an acquire fence keeps the reason loads after it. The other side, a cancel's -1
            // seen before its own clock read, is `kova_clock_after_stores`'s; no sequentially
            // consistent operation pairs with this fence, so a stronger one orders nothing
            // more, and on x86-64 costs a locked instruction per read.
            __atomic_thread_fence(__ATOMIC_ACQUIRE);
            read_clock = true;
        }
        const uint64_t d = kova_stop_due(x, w);
        if (d != UINT64_MAX && (d < due || (d == due && x->due == KOVA_TIMED_OUT))) {
            deadline = x;
            due = d;
        }
    }
    int reason = 0;
    uint64_t first = UINT64_MAX;
    for (; s != NULL; s = s->parent) {
        for (const struct kova_stop *x = s; x != NULL; x = x == s ? s->group : NULL) {
            const int r = kova_stop_cancelled(x);
            if (r == 0) continue;
            const uint64_t at = kova_stop_at(x, w);
            // Decide at the clock sample, not at a request observed later.
            // Otherwise that request could win just before an earlier limit
            // is seen to have passed on the next call.
            if (read_clock && at > now) continue;
            if (reason == 0 || at < first) {
                reason = r;
                first = at;
            }
        }
    }
    if (deadline != NULL && due <= now && (reason == 0 || due <= first)) return deadline->due;
    return reason;
}

// The earliest deadline on `s`'s chain, when a wait through it ends at the latest;
// `UINT64_MAX` for none.
__attribute__((unused)) static uint64_t kova_stop_until(const struct kova_stop *s) {
    uint64_t until = UINT64_MAX;
    const struct kova_world *w = s == NULL ? NULL : s->world;
    for (; s != NULL; s = s->parent) {
        const uint64_t due = kova_stop_due(s, w);
        if (due < until) until = due;
    }
    return until;
}

// One more holder of `s`'s address, when it is on the heap. The count orders nothing but the
// free: a caller already holds the stop, so the add is relaxed, and the last release frees it
// after an acquire, every other release being a release.
static void kova_stop_hold(const struct kova_stop *s) {
    struct kova_stop *x = (struct kova_stop *)s;
    if (x != NULL && __atomic_load_n(&x->refs, __ATOMIC_RELAXED) > 0) __atomic_fetch_add(&x->refs, 1, __ATOMIC_RELAXED);
}

// A holder of `s`'s address lets it go: the last frees it, and lets go of the stops it was
// made from.
static void kova_stop_release(const struct kova_stop *s) {
    while (s != NULL) {
        struct kova_stop *x = (struct kova_stop *)s;
        if (__atomic_load_n(&x->refs, __ATOMIC_RELAXED) == 0 || __atomic_sub_fetch(&x->refs, 1, __ATOMIC_ACQ_REL) > 0) return;
        const struct kova_stop *parent = x->parent;
        const struct kova_stop *after = x->after;
        free(x);
        kova_stop_release(after);
        s = parent;
    }
}

// `os::limited(stop)`: whether a time limit, an `io.within(d)`'s stop, is anywhere on
// `stop`'s chain. A stop adds no time, requested or not, `stop.after(d)`'s included: so a
// client wait through an `io` with none panics on every run, and the compiler rejects
// calls whose missing limit it can prove.
__attribute__((unused)) KOVA_RT bool kova_os_limited(void *stop, const char *at) {
    (void)at;
    for (const struct kova_stop *s = stop; s != NULL; s = s->parent) {
        if (s->due == KOVA_TIMED_OUT) return true;
    }
    return false;
}

// `os::stopped(stop)`.
__attribute__((unused)) KOVA_RT uint8_t kova_os_stopped(void *stop, const char *at) {
    (void)at;
    kova_cpu_switch();
    return (uint8_t)kova_stop_reason(stop);
}

// Defined by `wait.h`, `turns.h` and `signal.h`, which come after.
static void kova_stop_cancel(struct kova_stop *s, int reason, struct kova_world *w);
static struct kova_world *kova_stop_requester(void);
static void kova_signals_let_go(struct kova_stop *s);

// `os::deadline(world, stop, ns)`: `io.within(d)`'s stop, which stops `ns` nanoseconds from
// now on world `world`'s clock, the real OS's for NULL, and with `stop`, the stop of the
// capability it is made from. One made from a capability that has stopped keeps that
// stop's reason, the first, with no time of its own. Let go by `os::stop_drop`.
__attribute__((unused)) KOVA_RT void *kova_os_deadline(void *world, void *stop, uint64_t ns, const char *at) {
    struct kova_world *w = world == NULL ? NULL : kova_sim_mine(world, at);
    const uint64_t now = kova_stop_clock(w);
    uint64_t until = ns >= UINT64_MAX - now ? UINT64_MAX - 1 : now + ns;
    if (kova_stop_reason(stop) != 0) until = UINT64_MAX;
    struct kova_stop *s = kova_alloc(sizeof *s, at);
    *s = (struct kova_stop){.until = until, .world = w, .parent = stop, .due = KOVA_TIMED_OUT, .refs = 1};
    kova_stop_hold(stop);
    return s;
}

// `os::until(world, stop, after)`: `io.until(after)`'s stop, which stops once `after`, a
// `std::Stop`'s, happens, at once if it has, and with `stop`, the stop of the capability it
// is made from, on world `world`. One made from a capability that has stopped keeps that
// stop's reason, as a deadline does. Let go by `os::stop_drop`.
__attribute__((unused)) KOVA_RT void *kova_os_until(void *world, void *stop, void *after, const char *at) {
    struct kova_world *w = world == NULL ? NULL : kova_sim_mine(world, at);
    struct kova_stop *s = kova_alloc(sizeof *s, at);
    const struct kova_stop *on = kova_stop_reason(stop) != 0 ? NULL : after;
    *s = (struct kova_stop){.until = UINT64_MAX, .world = w, .parent = stop, .after = on, .due = KOVA_CANCELLED, .refs = 1};
    kova_stop_hold(stop);
    kova_stop_hold(on);
    return s;
}

// `os::stop_new()`: a `std::Stop`, not happened.
__attribute__((unused)) KOVA_RT void *kova_os_stop_new(const char *at) {
    const struct kova_world *w = kova_stop_requester();
    struct kova_stop *s = kova_alloc(sizeof *s, at);
    *s = (struct kova_stop){.until = UINT64_MAX, .due = KOVA_CANCELLED, .refs = 1, .made = w == NULL ? 0 : w->id};
    return s;
}

// `os::stop_after(stop, ns)`: `stop.after(d)`'s, which happens `ns` nanoseconds after `stop`
// does, on the clock of the world that reads it.
__attribute__((unused)) KOVA_RT void *kova_os_stop_after(void *stop, uint64_t ns, const char *at) {
    struct kova_stop *s = kova_alloc(sizeof *s, at);
    *s = (struct kova_stop){.until = UINT64_MAX, .after = stop, .grace = ns, .due = KOVA_CANCELLED, .refs = 1};
    kova_stop_hold(stop);
    return s;
}

__attribute__((unused)) KOVA_RT void kova_os_stop_hold(void *stop, const char *at) {
    (void)at;
    kova_stop_hold(stop);
}

// `os::stop_drop(stop)`: a `std::Stop`, or a narrowed `io`, is gone; its stop is freed once
// nothing made from it holds it.
__attribute__((unused)) KOVA_RT void kova_os_stop_drop(void *stop, const char *at) {
    (void)at;
    kova_signals_let_go(stop);
    kova_stop_release(stop);
}

// `os::stop_request(stop)`: the `std::Stop` happens, now on the clock of the world it is
// requested in, unless it has; every wait through an `io` joined to it ends, as at a cancel.
// In a simulated world's turns, then a switch point (provisional), as every call through
// the world is: the tasks it woke may run.
__attribute__((unused)) KOVA_RT void kova_os_stop_request(void *stop, const char *at) {
    struct kova_world *w = kova_stop_requester();
    kova_stop_cancel(stop, KOVA_CANCELLED, w);
    kova_signals_let_go(stop);
    if (w != NULL && w->turns != NULL) kova_sim_here(w, at);
}

// `os::stop_requested(stop)`: read requests, not deadlines. A zero grace forwards an
// upstream request without a clock, but cannot expose expiry of a positive grace earlier
// in the chain. Keep the switch point so other tasks can make requests.
__attribute__((unused)) KOVA_RT bool kova_os_stop_requested(void *stop, const char *at) {
    struct kova_world *w = kova_stop_requester();
    if (w != NULL && w->turns != NULL) kova_sim_here(w, at);
    else kova_cpu_switch();
    for (const struct kova_stop *s = stop; s != NULL; s = s->after) {
        if (kova_stop_cancelled(s) != 0) return true;
        if (s->grace != 0) break;
    }
    return false;
}

// A task's narrowed capability and its new stop. Either the original capability's stop
// or the group's stop ends the task's new stop. Both fields live in the task record.
struct kova_narrowed {
    void *cap[2];
    struct kova_stop stop;
};

