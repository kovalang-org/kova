#ifdef KOVA_INTERNAL_IO_EPOLL
#include <sys/epoll.h>

#define KOVA_IO_MAX_WORKERS 4
#if defined(KOVA_INTERNAL_IO_WORKERS) && (KOVA_INTERNAL_IO_WORKERS < 1 || KOVA_INTERNAL_IO_WORKERS > KOVA_IO_MAX_WORKERS)
#error "KOVA_INTERNAL_IO_WORKERS must be between 1 and 4"
#endif

struct kova_io_heap {
    struct kova_io_wait **items;
    size_t len, cap;
};

struct kova_io_bucket {
    struct kova_io_fd *by_fd, *by_token;
};

// With movable stacks one poller owns the fd and timer indexes under
// the scheduler lock. Otherwise each worker owns its dispatcher and started stacks. Only its queue of
// admitted, unstarted records and its wake inbox are shared. The root drives from its
// native stack at waits and successful accepts; the other workers run a loop.
struct kova_io_worker {
    struct kova_io_pool *pool;
#ifdef KOVA_CPU_FIBERS
    size_t pending, outside_io;
#else
    pthread_t thread;
    // Under pool->lock. Load includes running/parked stacks; queued does not.
    struct kova_task *first, *last;
    size_t load, queued;

    // Reserved CPU starts from this worker's current fiber; only it sees them.
    struct kova_task *cpu_first, *cpu_last;
    struct kova_fiber_context native;
    struct kova_io_wait *parked;
#endif

    struct kova_io_heap timers, ready;
    struct kova_io_bucket *fds;
    size_t fd_count, fd_cap;
    uint64_t generation, age;
    size_t page;
    int epoll;
#ifndef KOVA_CPU_FIBERS
    size_t stack_count;
    void *stacks[16];
#endif

    // Buffered kernel records contain only tokens, never pointers to arms.
    struct epoll_event events[32];
    size_t event_next, event_count;
    struct kova_wait_wake wake;
#ifdef KOVA_TRACE
    uint64_t held_turn; // Odd while running a known task, even on the dispatcher.
    uint64_t held_word_wait; // Odd in a private runtime futex wait.
    const struct kova_io_site *held_site;
    pid_t held_tid;
    clockid_t held_clock;
    int held_proc_fd; // Opened only by the watchdog; closed after joining it.
#endif
};

#ifndef KOVA_CPU_FIBERS
struct kova_io_pool {
    struct kova_group *root;
    struct kova_word_lock lock; // Below the group lock. Never held across dispatch.
    bool quit;
    size_t count;
#ifdef KOVA_TRACE
    pthread_t hold_watch;
#endif
    struct kova_io_worker workers[KOVA_IO_MAX_WORKERS];
};

struct kova_io_fiber {
    struct kova_fiber_context context;
    struct kova_fiber_guard guard;
    struct kova_io_locals locals;
    struct kova_io_worker *owner;
    struct kova_task *job; // Only until the stock runner takes the record.
#ifdef KOVA_TRACE
    const struct kova_io_site *site;
#endif
    bool done;
};

#endif

// One registration per live fd *on this worker*. Sockets can move between
// workers. Independent halves can wait in different epolls at the same time;
// each call keeps its part live through retirement (see net.h).
struct kova_io_fd {
    int fd;
    uint64_t token;
    // Two independent chains through the same live registrations.
    struct kova_io_fd *fd_next, *token_next;
    struct kova_io_arm *arms;
};

struct kova_io_arm {
    struct kova_io_fd *fd;
    struct kova_io_wait *wait;
    struct kova_io_arm *next, **link;
};

// Lives on the waiting stack, native or fiber. A native wait drives dispatch
// on that same stack until retired; it needs no second stack or fiber switch.
struct kova_io_wait {
#ifdef KOVA_CPU_FIBERS
    struct kova_waiter *target;
    bool outside_io;
#else
    struct kova_io_fiber *fiber;
    struct kova_io_wait *next, **link;
    struct kova_waiter waiter;
#endif
    // In exactly one indexed heap, or neither (slot == 0).
    size_t slot; // One-based.
    uint64_t rank, age;
    bool ready;
    // A socket operation has one arm; capture can also wait on two pipes
    // and a pidfd as one operation. Arms in a set are distinct.
    struct kova_io_arm arms[3];
    size_t count;
    unsigned *socket_waits;
    uint64_t until;
    uint32_t interests;
    bool armed;
};

// A join parks rather than running another I/O task on its own stack.
static inline struct kova_task *kova_io_help(struct kova_group *g) {
    (void)g;
    return NULL;
}

#ifndef KOVA_CPU_FIBERS
// Runtime helpers on this thread share the worker and its current fiber.
#define kova_io_current (kova_state_here()->io_current)
#define kova_io_owner (kova_state_here()->io_owner)
static const size_t kova_io_remote_staging = 16;
static void kova_io_boot(struct kova_group *g, const char *at);

static inline bool kova_wake_is_local(const struct kova_wait_wake *wake) {
    const struct kova_io_worker *w = kova_io_owner;
    return w != NULL && wake == &w->wake;
}

KOVA_FN void kova_io_open(struct kova_group *g, bool real_io, const char *at) {
    if (!real_io) {
        // Simulated turns still use native waits and keep a reference to
        // their native root's shared-hold list. CPU groups don't need either.
        if (g->world != NULL && kova_io_group != NULL)
            kova_panic("simulated taskgroup in the internal epoll slice", at);
        return;
    }
    if (kova_io_group == NULL) {
        // Real-I/O descendants of native tasks use the stock thread scheduler.
        if (kova_task_now != NULL || kova_sim_now != NULL) return;
        kova_io_boot(g, at);
    }
    g->io_worker = kova_io_owner;
}

static void kova_io_enqueue(struct kova_task *t, const char *at) {
    struct kova_group *g = t->group;
    struct kova_io_worker *w = g->io_worker;
    struct kova_io_pool *pool = w->pool;
    if (kova_io_group != pool->root) kova_panic("real-I/O task submitted outside its internal epoll group", at);
    kova_word_lock_take(&pool->lock);
    if (g == pool->root) {
        // Spread independent admissions. Bound remote staging without making
        // spawn wait or imposing a new group cap: the root queue is the fallback.
        // Nested groups always enqueue on their opener (including promotion).
        for (size_t i = 1; i < pool->count; i++) {
            struct kova_io_worker *candidate = &pool->workers[i];
            if (candidate->queued < kova_io_remote_staging && candidate->load < w->load) w = candidate;
        }
    }
    const bool wake = w != kova_io_owner && w->first == NULL;
    if (w->last != NULL) w->last->queued = t;
    else w->first = t;
    w->last = t;
    w->queued++;
    w->load++;
    if (wake) kova_post_after_drop(&w->wake.wakeup);
    kova_word_lock_drop(&pool->lock);
}

static void kova_io_unmap_stack(struct kova_io_worker *w, void *mapping) {
    // Another stack may be mapped over a part of this one: forget its bounds.
    kova_stack_asked = (struct kova_stack_room){0};
    if (munmap(mapping, w->page + KOVA_STACK_SIZE) != 0)
        kova_panic("can't release an internal fiber stack", "a block's wait");
}

static void kova_io_cache_stack(struct kova_io_worker *w, void *mapping) {
    // Keep the guard and at most the top 16 KiB (the stack grows down).
    // The advised range has physical pages only where the fiber touched it.
    const size_t keep = (16 * 1024 / w->page) * w->page;
    if (w->stack_count < sizeof w->stacks / sizeof w->stacks[0] &&
        madvise((char *)mapping + w->page, KOVA_STACK_SIZE - keep, MADV_DONTNEED) == 0) {
        w->stacks[w->stack_count++] = mapping;
    } else {
        kova_io_unmap_stack(w, mapping);
    }
}

#endif

// Both CPU and I/O stacks grow down towards a guard page.
static char *kova_fiber_map(size_t page, const char *at) {
    const size_t len = page + KOVA_STACK_SIZE;
    char *stack = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_STACK, -1, 0);
    if (stack == MAP_FAILED || mprotect(stack, page, PROT_NONE) != 0)
        kova_panic("can't make a guarded internal fiber stack", at);
    return stack;
}

#ifndef KOVA_CPU_FIBERS
static char *kova_io_stack(struct kova_io_worker *w, const char *at) {
    if (w->stack_count != 0) return w->stacks[--w->stack_count];
    return kova_fiber_map(w->page, at);
}

#ifdef KOVA_TRACE
// The worker is the only writer. The watchdog reads the epoch, the OS thread
// identity and static metadata, never a task record or a frame on its stack.
static void kova_io_hold_turn(struct kova_io_worker *w) {
    const uint64_t turn = __atomic_load_n(&w->held_turn, __ATOMIC_RELAXED);
    __atomic_store_n(&w->held_turn, turn + 1, __ATOMIC_RELEASE);
}

// A private runtime lock can sleep while its holder is descheduled. Mark
// that wait without ending the turn: the task still hasn't yielded its worker.
static void kova_io_hold_word_wait(void) {
    struct kova_io_fiber *f = kova_io_current;
    if (f == NULL || f->site == NULL) return;
    uint64_t *wait = &f->owner->held_word_wait;
    const uint64_t epoch = __atomic_load_n(wait, __ATOMIC_RELAXED);
    __atomic_store_n(wait, epoch + 1, __ATOMIC_RELEASE);
}

static void kova_io_hold_begin(struct kova_io_fiber *f) {
    __atomic_store_n(&f->owner->held_site, f->site, __ATOMIC_RELEASE);
    kova_io_hold_turn(f->owner);
}

// The generated runner supplies the task's name and spawn site the first
// time it runs. The fiber reuses them on resumption, including cleanup.
KOVA_FN void kova_io_task_site(const struct kova_io_site *site) {
    struct kova_io_fiber *f = kova_io_current;
    if (f == NULL) return;
    f->site = site;
    kova_io_hold_begin(f);
}

#define KOVA_IO_TASK_SITE(name, where) do { \
    static const struct kova_io_site site = {.fn = (name), .at = (where)}; \
    kova_io_task_site(&site); \
} while (0)

// Sites already reported, kept in static storage: the checking heap would count a
// block as the program's leak. Past this many sites a note can repeat; it still prints.
enum { kova_io_held_sites = 64 };
KOVA_STATE pthread_mutex_t kova_io_held_lock = PTHREAD_MUTEX_INITIALIZER;
KOVA_STATE const struct kova_io_site *kova_io_held_reported[kova_io_held_sites];
KOVA_STATE size_t kova_io_held_count;

enum { kova_io_hold_ms = 100 };

static void kova_io_held_note(const struct kova_io_site *site) {
    // A generic spawn can emit more than one copy of the same source site.
    pthread_mutex_lock(&kova_io_held_lock);
    for (size_t i = 0; i < kova_io_held_count; i++) {
        const struct kova_io_site *seen = kova_io_held_reported[i];
        if (seen == site || strcmp(seen->at, site->at) == 0) {
            pthread_mutex_unlock(&kova_io_held_lock);
            return;
        }
    }
    if (kova_io_held_count < kova_io_held_sites) kova_io_held_reported[kova_io_held_count++] = site;
    pthread_mutex_unlock(&kova_io_held_lock);
    char ms[16];
    snprintf(ms, sizeof ms, "%d", kova_io_hold_ms);
    // Cancellable output, with no runtime or stdio lock held across it.
    struct kova_diag d = {0};
    KOVA_DIAG_RECORD(&d, kova_diag_text("note[io-thread-held]: task `"), kova_diag_text(site->fn),
                     kova_diag_text("` (spawned at "), kova_diag_text(site->at),
                     kova_diag_text(") held a shared I/O thread for more than "), kova_diag_text(ms),
                     kova_diag_text(" ms without waiting. Spawn long computations on `cpu`. If C can wait or take a "
                                    "long time, use `#c(blocks)` rather than `#c(never_blocks)` if it can run on another thread.\n"));
}

struct kova_io_hold_sample {
    uint64_t turn, word_wait, wall_start, cpu_start;
    uint64_t cpu_last, blocked_at, blocked_ns;
};

enum { kova_io_hold_unopened = -2, kova_io_hold_no_proc = -1 };

// Linux reports a syscall number only for a blocked thread, -1 for an
// exception such as a page fault, and "running" for a runnable thread.
// EAGAIN means the thread changed state while the kernel sampled it.
static int kova_io_hold_blocked(struct kova_io_worker *w) {
    if (w->held_proc_fd == kova_io_hold_unopened) {
        char path[64];
        snprintf(path, sizeof path, "/proc/self/task/%d/syscall", (int)w->held_tid);
        // Publish the descriptor to the pool before cancellation can stop us.
        int prior;
        pthread_setcancelstate(PTHREAD_CANCEL_DISABLE, &prior);
        w->held_proc_fd = kova_fd_above_stdio(open(path, O_RDONLY | O_CLOEXEC));
        if (w->held_proc_fd < 0 && errno == EINTR) w->held_proc_fd = kova_io_hold_unopened;
        pthread_setcancelstate(prior, NULL);
    }
    if (w->held_proc_fd < 0) return w->held_proc_fd == kova_io_hold_unopened ? 0 : -1;
    char first;
    const ssize_t n = pread(w->held_proc_fd, &first, 1, 0);
    if (n != 1) return n < 0 && (errno == EAGAIN || errno == EINTR) ? 0 : -1;
    return first >= '0' && first <= '9';
}

static uint64_t kova_io_hold_cpu(clockid_t clock) {
    struct timespec t;
    return clock_gettime(clock, &t) == 0
        ? (uint64_t)t.tv_sec * 1000000000u + (uint64_t)t.tv_nsec : UINT64_MAX;
}

static bool kova_io_hold_elapsed(struct kova_io_worker *w, struct kova_io_hold_sample *s, uint64_t turn) {
    const uint64_t limit = kova_io_hold_ms * 1000000u;
    if ((turn & 1) == 0 || (s->turn == turn && s->wall_start == 0)) return false;
    const uint64_t wait = __atomic_load_n(&w->held_word_wait, __ATOMIC_ACQUIRE);
    const uint64_t now = kova_sys_monotonic();
    const uint64_t cpu = kova_io_hold_cpu(w->held_clock);
    if (s->turn != turn) {
        *s = (struct kova_io_hold_sample){.turn = turn, .word_wait = wait, .wall_start = now,
                                         .cpu_start = cpu, .cpu_last = cpu};
        return false;
    }
    if (s->word_wait != wait) {
        s->word_wait = wait;
        s->wall_start = now; // Fallback only; keep charge already earned in this turn.
        s->blocked_at = 0;
    }

    if (cpu == UINT64_MAX || s->cpu_start == UINT64_MAX) goto wall_time;
    const uint64_t charge = cpu - s->cpu_start + s->blocked_ns;
    if (charge > limit) return true;
    if (w->held_proc_fd == kova_io_hold_no_proc) goto wall_time;

    // Read procfs only if the worker stopped consuming CPU. Two blocked
    // samples with no intervening CPU or private lock wait bound a syscall wait.
    const bool stalled = cpu == s->cpu_last;
    s->cpu_last = cpu;
    const int blocked = stalled && !(wait & 1) ? kova_io_hold_blocked(w) : 0;
    if (blocked < 0) goto wall_time;
    if (blocked) {
        // The worker can run between our clock and procfs reads, then block
        // on a different syscall. Don't charge the interval in that case.
        const uint64_t after = kova_io_hold_cpu(w->held_clock);
        if (after == UINT64_MAX) goto wall_time;
        if (after == cpu && wait == __atomic_load_n(&w->held_word_wait, __ATOMIC_ACQUIRE)) {
            const uint64_t elapsed = s->blocked_at != 0 ? now - s->blocked_at : 0;
            s->blocked_ns += elapsed;
            s->blocked_at = kova_sys_monotonic();
            return charge + elapsed > limit;
        }
    }
    s->blocked_at = 0;
    return false;

wall_time:
    // Without procfs or a usable CPU clock, use the wall time since the
    // last private wait (or the start of the turn, if there wasn't one).
    s->blocked_at = 0;
    return !(wait & 1) && now - s->wall_start > limit &&
        wait == __atomic_load_n(&w->held_word_wait, __ATOMIC_ACQUIRE);
}

static void *kova_io_hold_watch(void *arg) {
    struct kova_io_pool *pool = arg;
    struct kova_io_hold_sample samples[KOVA_IO_MAX_WORKERS] = {0};
    for (;;) {
        struct timespec tick = {.tv_nsec = 10000000};
        while (nanosleep(&tick, &tick) != 0) {
            if (errno != EINTR) return NULL;
        }

        for (size_t i = 0; i < pool->count; i++) {
            struct kova_io_worker *w = &pool->workers[i];
            const uint64_t turn = __atomic_load_n(&w->held_turn, __ATOMIC_ACQUIRE);
            if (!kova_io_hold_elapsed(w, &samples[i], turn)) continue;
            const struct kova_io_site *site = __atomic_load_n(&w->held_site, __ATOMIC_ACQUIRE);
            // If the site load saw a later task's store, this acquire
            // must see the intervening end of the old turn (or later).
            if (turn == __atomic_load_n(&w->held_turn, __ATOMIC_ACQUIRE)) {
                kova_io_held_note(site);
                samples[i].wall_start = 0; // Only check this turn once.
            }
        }
    }
}
#endif

// Retain the reserved slot, but leave thread supply (which may have to create
// a pthread) to the dispatcher. Spawn and any group locks stay on the fiber.
static bool kova_io_defer_cpu_start(struct kova_task *t) {
    if (kova_io_current == NULL) return false;
    struct kova_io_worker *w = kova_io_current->owner;
    t->queued = NULL; // No longer on the group's pending list.
    if (w->cpu_last != NULL) w->cpu_last->queued = t;
    else w->cpu_first = t;
    w->cpu_last = t;
    return true;
}

#if __has_feature(thread_sanitizer)
// ThreadSanitizer runs a signal handler at once only on a thread blocked in a call it
// intercepts; any other signal waits on the thread's current fiber until that fiber next
// returns from an intercepted call. A fiber stays current for it through part of a switch
// and of its own destroy, after its last such call, and one that parks or ends there keeps
// the signal for ever: a SIGTERM that `std::Stop.on` holds would never request the stop.
// So every signal stays blocked across both. Blocking runs what is queued
// (`pthread_sigmask` is intercepted), and a signal that comes meanwhile waits in the
// kernel until the fiber switched to puts the mask back.
KOVA_LOCAL(sigset_t, kova_io_signal_mask)
#define kova_io_signal_mask (*kova_io_signal_mask_here())

static void kova_io_block_signals(void) {
    sigset_t all;
    sigfillset(&all);
    pthread_sigmask(SIG_SETMASK, &all, &kova_io_signal_mask);
}

static void kova_io_unblock_signals(void) {
    pthread_sigmask(SIG_SETMASK, &kova_io_signal_mask, NULL);
}
#else
static void kova_io_block_signals(void) {}
static void kova_io_unblock_signals(void) {}
#endif

// A fresh fiber unblocks signals in `kova_io_entry`.
static void kova_io_swap(struct kova_fiber_context *from, const struct kova_fiber_context *to, bool last) {
    kova_park_check();
    kova_io_block_signals();
    kova_fiber_swap(from, to, last);
    kova_io_unblock_signals();
}

static void kova_io_run(struct kova_io_fiber *f) {
    // Every entry to the dispatcher from program code saves errno on its
    // own stack and restores it on return. Only a fresh stack needs it set.
    struct kova_thread_state *state = kova_state_here();
    const struct kova_io_locals root = kova_io_save_state(state);
    state->io_current = f;
    kova_io_restore_state(state, f->locals);
    // Keep kova_stack_top for the native stack and use just this exact guard
    // in the fault handler while on the fiber. The alt stack stays native.
    state->io_guard = &f->guard;
    kova_io_swap(&f->owner->native, &f->context, false);
    state = kova_state_here();
    state->io_guard = NULL;
    state->io_current = NULL;
    kova_io_restore_state(state, root);
    struct kova_io_worker *w = f->owner;
    if (w->cpu_first != NULL) {
        // The fiber closed its watchdog turn before swapping back here.
        struct kova_task *t = w->cpu_first;
        w->cpu_first = w->cpu_last = NULL;
        do {
            struct kova_task *next = t->queued;
            t->queued = NULL;
            kova_thread_go(kova_cpu_worker, t, t->at);
            t = next;
        } while (t != NULL);
    }
    if (!f->done) return; // Parked; its stack and stop chain are still live.

#if __has_feature(thread_sanitizer)
    kova_io_block_signals();
    __tsan_destroy_fiber(f->context.tsan);
    kova_io_unblock_signals();
#endif
    kova_io_cache_stack(w, (void *)f->guard.lo);
    free(f);
    state = kova_word_lock_take(&w->pool->lock);
    w->load--;
    kova_word_lock_drop_on(&w->pool->lock, state);
}

static void kova_io_yield(struct kova_io_fiber *f, bool done) {
#ifdef KOVA_TRACE
    if (f->site != NULL) kova_io_hold_turn(f->owner);
#endif
    kova_io_swap(&f->context, &f->owner->native, done);
#ifdef KOVA_TRACE
    if (f->site != NULL) kova_io_hold_begin(f);
#endif
}

__attribute__((noreturn, noinline)) static void kova_io_run_job(struct kova_io_fiber *f) {
    struct kova_task *t = f->job;
    f->job = NULL;
    kova_task_run(t);
    // The stock runner has counted completion and may have freed the record.
    // Only the dispatcher off this stack can now reclaim the fiber itself.
    f->done = true;
    kova_io_yield(f, true);
    kova_invariant_trap();
}

// Fresh stacks have no suspended switch frame to finish the ASan handoff.
__attribute__((noreturn)) KOVA_FIBER_NO_SANITIZE static void kova_io_entry(void) {
    struct kova_io_fiber *f = kova_io_current;
#if __has_feature(address_sanitizer)
    struct kova_fiber_context *root = &f->owner->native;
    __sanitizer_finish_switch_fiber(NULL, &root->bottom, &root->size);
#endif
    kova_io_unblock_signals();
    errno = 0;
    kova_io_run_job(f);
}

static struct kova_task *kova_io_take(struct kova_io_worker *w) {
    struct kova_thread_state *state = kova_word_lock_take(&w->pool->lock);
    struct kova_task *t = w->first;
    if (t != NULL) {
        w->first = t->queued;
        if (w->first == NULL) w->last = NULL;
        w->queued--;
        t->queued = NULL;
    }
    kova_word_lock_drop_on(&w->pool->lock, state);
    return t;
}

static void kova_io_start(struct kova_io_worker *w, struct kova_task *t) {
    char *stack = kova_io_stack(w, t->at);
    struct kova_io_fiber *f = kova_alloc(sizeof *f, t->at);
    *f = (struct kova_io_fiber){.context = kova_fiber_enter(stack + w->page, KOVA_STACK_SIZE, kova_io_entry),
                               .guard = {(uintptr_t)stack, w->page}, .locals = {.caller = t->at},
                               .owner = w, .job = t};
    kova_io_run(f);
}

#endif

static size_t kova_io_bucket(uint64_t key, size_t cap) {
    key ^= key >> 33;
    key *= UINT64_C(0xff51afd7ed558ccd);
    key ^= key >> 33;
    return key & (cap - 1);
}

static struct kova_io_fd *kova_io_find_fd(struct kova_io_worker *w, int fd) {
    if (w->fd_cap == 0) return NULL;
    struct kova_io_fd *p = w->fds[kova_io_bucket(fd, w->fd_cap)].by_fd;
    while (p != NULL && p->fd != fd) p = p->fd_next;
    return p;
}

static struct kova_io_fd *kova_io_find_token(struct kova_io_worker *w, uint64_t token) {
    if (w->fd_cap == 0) return NULL;
    struct kova_io_fd *p = w->fds[kova_io_bucket(token, w->fd_cap)].by_token;
    while (p != NULL && p->token != token) p = p->token_next;
    return p;
}

static void kova_io_index_token(struct kova_io_worker *w, struct kova_io_fd *fd) {
    struct kova_io_fd **head = &w->fds[kova_io_bucket(fd->token, w->fd_cap)].by_token;
    fd->token_next = *head;
    *head = fd;
}

static void kova_io_index_fd(struct kova_io_worker *w, struct kova_io_fd *fd) {
    struct kova_io_fd **head = &w->fds[kova_io_bucket(fd->fd, w->fd_cap)].by_fd;
    fd->fd_next = *head;
    *head = fd;
}

static void kova_io_grow_fds(struct kova_io_worker *w, const char *at) {
    const size_t old_cap = w->fd_cap;
    struct kova_io_bucket *old = w->fds;
    w->fd_cap = old_cap != 0 ? 2 * old_cap : 16;
    w->fds = calloc(w->fd_cap, sizeof *w->fds);
    if (w->fds == NULL) kova_panic("can't index internal epoll file descriptors", at);
    for (size_t i = 0; i < old_cap; i++) {
        for (struct kova_io_fd *p = old[i].by_fd, *next; p != NULL; p = next) {
            next = p->fd_next;
            kova_io_index_fd(w, p);
            kova_io_index_token(w, p);
        }
    }
    free(old);
}

static struct kova_io_fd *kova_io_get_fd(struct kova_io_worker *w, int number, const char *at) {
    struct kova_io_fd *fd = kova_io_find_fd(w, number);
    if (fd != NULL) return fd;
    if (w->fd_count == w->fd_cap) kova_io_grow_fds(w, at);
    fd = kova_alloc(sizeof *fd, at);
    *fd = (struct kova_io_fd){.fd = number};
    kova_io_index_fd(w, fd);
    w->fd_count++;
    return fd;
}

static void kova_io_forget_fd(struct kova_io_worker *w, struct kova_io_fd *fd) {
    struct kova_io_fd **link = &w->fds[kova_io_bucket(fd->fd, w->fd_cap)].by_fd;
    while (*link != fd) link = &(*link)->fd_next;
    *link = fd->fd_next;
    w->fd_count--;
    free(fd);
}

// Publish a new token even on a MOD with the same mask. Look it up again
// at delivery: a stored event never carries an address it can dereference.
static bool kova_io_sync_fd(struct kova_io_worker *w, struct kova_io_fd *fd, bool shared, const char *at) {
    const int op = fd->token == 0 ? EPOLL_CTL_ADD : EPOLL_CTL_MOD;
    if (fd->token != 0) {
        struct kova_io_fd **link = &w->fds[kova_io_bucket(fd->token, w->fd_cap)].by_token;
        while (*link != fd) link = &(*link)->token_next;
        *link = fd->token_next;
    }
    if (fd->arms == NULL) {
        if (epoll_ctl(w->epoll, EPOLL_CTL_DEL, fd->fd, NULL) != 0)
            kova_panic("can't retire an internal fd wait", at);
        kova_io_forget_fd(w, fd);
        return true;
    }
    uint32_t mask = 0;
    for (struct kova_io_arm *a = fd->arms; a != NULL; a = a->next) mask |= a->wait->interests;
    if (++w->generation == 0) kova_panic("internal epoll token overflow", at);
    struct epoll_event ev = {.events = mask | EPOLLONESHOT, .data.u64 = w->generation};
    if (epoll_ctl(w->epoll, op, fd->fd, &ev) != 0) {
        // Files and some devices aren't pollable via epoll; try the transfer
        // off-worker. A closed inherited fd also reports through the syscall.
        if (!shared || op != EPOLL_CTL_ADD || (errno != EPERM && errno != EBADF))
            kova_panic("can't arm an internal fd wait", at);
        kova_io_forget_fd(w, fd);
        return false;
    }
    fd->token = w->generation;
    kova_io_index_token(w, fd);
    return true;
}

// Indexed min heaps: timers by cutoff, ready waits by original arm order.
// A wait can leave either heap through an fd event before reaching its root.
static void kova_io_heap_place(struct kova_io_heap *h, size_t i, struct kova_io_wait *wait) {
    h->items[i] = wait;
    wait->slot = i + 1;
}

static void kova_io_heap_move(struct kova_io_heap *h, size_t i, struct kova_io_wait *wait) {
    while (i > 0) {
        const size_t parent = (i - 1) / 2;
        if (h->items[parent]->rank <= wait->rank) break;
        kova_io_heap_place(h, i, h->items[parent]);
        i = parent;
    }
    while (i < h->len / 2) {
        size_t child = 2 * i + 1;
        if (child + 1 < h->len && h->items[child + 1]->rank < h->items[child]->rank) child++;
        if (h->items[child]->rank >= wait->rank) break;
        kova_io_heap_place(h, i, h->items[child]);
        i = child;
    }
    kova_io_heap_place(h, i, wait);
}

static void kova_io_heap_add(struct kova_io_heap *h, struct kova_io_wait *wait, uint64_t rank) {
    if (h->len == h->cap) {
        const size_t cap = h->cap != 0 ? 2 * h->cap : 16;
        if (cap > SIZE_MAX / sizeof *h->items) kova_panic("too many internal epoll waits", "a block's wait");
        void *items = realloc(h->items, cap * sizeof *h->items);
        if (items == NULL) kova_panic("can't index internal epoll waits", "a block's wait");
        h->items = items;
        h->cap = cap;
    }
    const size_t i = h->len++;
    wait->rank = rank;
    kova_io_heap_move(h, i, wait);
}

static void kova_io_heap_remove(struct kova_io_worker *w, struct kova_io_wait *wait) {
    if (wait->slot == 0) return;
    struct kova_io_heap *h = wait->ready ? &w->ready : &w->timers;
    const size_t i = wait->slot - 1;
    if (i != --h->len) kova_io_heap_move(h, i, h->items[h->len]);
    wait->slot = 0;
}

#ifndef KOVA_CPU_FIBERS
static void kova_io_make_ready(struct kova_io_worker *w, struct kova_io_wait *wait) {
    if (wait->ready) return;
    kova_io_heap_remove(w, wait);
    wait->ready = true;
    kova_io_heap_add(&w->ready, wait, wait->age);
}

static void kova_io_set_timer(struct kova_io_worker *w, struct kova_io_wait *wait) {
    uint64_t due = kova_stop_until(wait->waiter.stop);
    if (wait->until < due) due = wait->until;
    if (wait->slot != 0 && wait->rank == due) return;
    kova_io_heap_remove(w, wait);
    if (due != UINT64_MAX) kova_io_heap_add(&w->timers, wait, due);
}

#endif

// Retire only this operation. Rearm survivors before retry or cleanup, and
// unlink from the stop registry before the waiting stack can be freed.
static void kova_io_retire(struct kova_io_worker *w, struct kova_io_wait *wait) {
#ifndef KOVA_CPU_FIBERS
    *wait->link = wait->next;
    if (wait->next != NULL) wait->next->link = wait->link;
#endif
    kova_io_heap_remove(w, wait);
    for (size_t i = 0; i < wait->count; i++) {
        struct kova_io_arm *a = &wait->arms[i];
        *a->link = a->next;
        if (a->next != NULL) a->next->link = a->link;
#ifdef KOVA_CPU_FIBERS
        // A socket keeps its one-shot registration until close.
        // A later wait replaces the token and samples the level with MOD.
        if (a->fd->arms == NULL && wait->socket_waits != NULL) continue;
#endif
        kova_io_sync_fd(w, a->fd, false, "a block's wait");
    }
#ifdef KOVA_CPU_FIBERS
    w->pending--;
    if (wait->outside_io) w->outside_io--;
    wait->armed = false;
#else
    kova_wait_retire(&wait->waiter);
    if (wait->socket_waits != NULL) __atomic_sub_fetch(wait->socket_waits, 1, __ATOMIC_RELAXED);
    wait->armed = false;
    if (wait->fiber != NULL) kova_io_run(wait->fiber);
#endif
}

// Keep sub-millisecond timers when the kernel supports them (Linux 5.11).
// Use the syscall so a newer libc is not required either. Older kernels
// and syscall filters can refuse it; recompute the remaining time then.
static int kova_io_poll_events(struct kova_io_worker *w, uint64_t until) {
    const int count = sizeof w->events / sizeof w->events[0];
    if (until == 0 || until == UINT64_MAX)
        return epoll_wait(w->epoll, w->events, count, until == 0 ? 0 : -1);
#ifdef SYS_epoll_pwait2
    const uint64_t now = kova_sys_monotonic();
    const uint64_t ns = until > now ? until - now : 0;
    const struct timespec delay = {.tv_sec = ns / 1000000000, .tv_nsec = ns % 1000000000};
    const int n = (int)syscall(SYS_epoll_pwait2, w->epoll, w->events, count, &delay, NULL, sizeof(uint64_t));
    if (n >= 0 || (errno != ENOSYS && errno != EPERM)) return n;
#endif
    return epoll_wait(w->epoll, w->events, count, kova_poll_ms(until));
}

static void kova_io_poll(struct kova_io_worker *w, uint64_t until) {
    const int n = kova_io_poll_events(w, until);
    if (n < 0 && errno != EINTR) kova_panic("can't wait on internal epoll", "a block's wait");
    w->event_next = 0;
    w->event_count = n > 0 ? (size_t)n : 0;
}

#ifndef KOVA_CPU_FIBERS
static void kova_io_enter_worker(struct kova_io_worker *w, const char *at) {
#ifdef KOVA_TRACE
    w->held_tid = (pid_t)syscall(SYS_gettid);
    // A negative ID names a Linux thread CPU clock. -1 is invalid.
    if (pthread_getcpuclockid(pthread_self(), &w->held_clock) != 0) w->held_clock = -1;
    w->held_proc_fd = kova_io_hold_unopened;
#endif
    kova_stack_start();
    stack_t alt;
    if (sigaltstack(NULL, &alt) != 0 || (alt.ss_flags & (SS_DISABLE | SS_ONSTACK)))
        kova_panic("internal fibers need a native alternate signal stack", at);
#if __has_feature(thread_sanitizer)
    w->native.tsan = __tsan_get_current_fiber();
#endif
    kova_io_owner = w;
    kova_io_group = w->pool->root;
}

#endif

static void kova_io_init_worker(struct kova_io_worker *w, struct kova_io_pool *pool, size_t page, const char *at) {
    // The first park can be a standard stream write, even with another
    // standard stream closed. Never leave a private fd in a stdio slot.
    const int epoll = kova_fd_above_stdio(epoll_create1(EPOLL_CLOEXEC));
    *w = (struct kova_io_worker){.pool = pool, .page = page, .epoll = epoll};
    struct epoll_event ev = {.events = EPOLLIN, .data.u64 = 0};
    if (w->epoll < 0 || kova_sys_wakeup_open(&w->wake.wakeup) != 0 ||
        epoll_ctl(w->epoll, EPOLL_CTL_ADD, w->wake.wakeup.os[0], &ev) != 0)
        kova_panic("can't start the internal epoll worker", at);
}

#ifndef KOVA_CPU_FIBERS
// Only inbox entries need a stop recheck. Timeouts and grace cutoffs already
// known to the worker are represented by one timer per operation.
static bool kova_io_dispatch_wait(struct kova_io_worker *w) {
    for (;;) {
        struct kova_thread_state *state = kova_word_lock_take(&w->wake.lock);
        struct kova_waiter *hint = w->wake.pending;
        bool notified = false;
        if (hint != NULL) {
            kova_wake_unlink(hint);
            notified = hint->notified;
        }
        kova_word_lock_drop_on(&w->wake.lock, state);
        if (hint == NULL) break;
        struct kova_io_wait *wait = (void *)((char *)hint - offsetof(struct kova_io_wait, waiter));
        if (notified || kova_stop_reason(hint->stop) != 0) kova_io_make_ready(w, wait);
        else if (!wait->ready) kova_io_set_timer(w, wait);
    }
    if (w->timers.len != 0) {
        const uint64_t now = kova_sys_monotonic();
        while (w->timers.len != 0 && w->timers.items[0]->rank <= now)
            kova_io_make_ready(w, w->timers.items[0]);
    }
    if (w->ready.len == 0) return false;
    kova_io_retire(w, w->ready.items[0]);
    return true;
}

#else
static void kova_poll_notify(struct kova_waiter *me);
#endif

// An arm can retire or acquire a new token while its event is buffered.
// Resolve on delivery, then run only the oldest matching arm on this fd.
static bool kova_io_deliver(struct kova_io_worker *w, struct epoll_event event) {
    if (event.data.u64 == 0) {
        kova_sys_wakeup_take(&w->wake.wakeup);
        return false;
    }
    struct kova_io_fd *fd = kova_io_find_token(w, event.data.u64);
    if (fd == NULL) return false;
    struct kova_io_wait *matched = NULL;
    for (struct kova_io_arm *a = fd->arms; a != NULL; a = a->next) {
        if (event.events & (a->wait->interests | EPOLLERR | EPOLLHUP)) matched = a->wait;
    }
    if (matched == NULL) return false;
    kova_io_retire(w, matched);
#ifdef KOVA_CPU_FIBERS
    kova_poll_notify(matched->target);
#endif
    return true;
}

static bool kova_io_arm_fds(struct kova_io_worker *w, struct kova_io_wait *wait, const int *fds,
                            size_t count, bool shared, const char *at) {
    for (size_t i = 0; i < count; i++) {
        struct kova_io_fd *fd = kova_io_get_fd(w, fds[i], at);
        struct kova_io_arm *a = &wait->arms[i];
        *a = (struct kova_io_arm){.fd = fd, .wait = wait, .next = fd->arms, .link = &fd->arms};
        if (fd->arms != NULL) fd->arms->link = &a->next;
        fd->arms = a;
        // Only a single shared fd can be refused. Owned fds must arm.
        if (!kova_io_sync_fd(w, fd, shared && count == 1, at)) return false;
    }
    return true;
}

#ifdef KOVA_CPU_FIBERS
static void kova_io_park_fds(const int *, size_t, uint32_t, unsigned *, const struct kova_stop *, uint64_t, bool, const char *);
#else
// One start, one non-fd wake and one fd operation per turn, even with a
// full kernel batch. Rearming survivors asks epoll for the current level.
static bool kova_io_step(struct kova_io_worker *w, bool block) {
    kova_park_check();
    struct kova_task *t = kova_io_take(w);
    if (t != NULL) kova_io_start(w, t);
    const bool woke = kova_io_dispatch_wait(w);
    if ((!block || woke) && w->parked == NULL) return true;
    if (w->event_next == w->event_count) {
        const uint64_t until = w->timers.len != 0 ? w->timers.items[0]->rank : UINT64_MAX;
        // A blocking poll follows an empty inbox drain that resumed no task.
        // Only another thread can publish between that drain and the poll's
        // return, and the first to do so rings the eventfd. Stop.on's signal
        // handler only writes to the signal reader's pipe.
        struct kova_thread_state *state = kova_word_lock_take(&w->pool->lock);
        const bool quit = w->pool->quit;
        const bool idle = w->first == NULL;
        kova_word_lock_drop_on(&w->pool->lock, state);
        if (quit) return false;
        kova_io_poll(w, block && !woke && idle ? until : 0);
    }
    while (w->event_next < w->event_count) {
        if (kova_io_deliver(w, w->events[w->event_next++])) break;
    }
    return true;
}

static void *kova_io_worker_main(void *arg) {
    struct kova_io_worker *w = arg;
    kova_io_enter_worker(w, "internal I/O worker startup");
    while (kova_io_step(w, true)) {
    }
    return NULL;
}

static void kova_io_boot(struct kova_group *g, const char *at) {
    const int saved = errno;
    bool compatible = kova_fiber_abi_supported();
    const long page = sysconf(_SC_PAGESIZE);
    compatible = compatible && page >= 16 && KOVA_STACK_SIZE % (size_t)page == 0;
    if (!compatible) {
        errno = saved;
        return; // No worker or stack exists yet; the group runs on threads.
    }
    struct kova_io_pool *pool = kova_alloc(sizeof *pool, at);
    pool->root = g;
    pool->quit = false;
#if defined(KOVA_INTERNAL_IO_WORKERS)
    pool->count = KOVA_INTERNAL_IO_WORKERS;
#elif defined(KOVA_INTERNAL_IO_AUTO)
    // Bound native workers and respect process affinity (containers/taskset).
    const size_t n = kova_sys_cpus();
    pool->count = n > KOVA_IO_MAX_WORKERS ? KOVA_IO_MAX_WORKERS : n;
#else
    pool->count = 1;
#endif
    pool->lock = (struct kova_word_lock)KOVA_WORD_LOCK_INIT;
    for (size_t i = 0; i < pool->count; i++)
        kova_io_init_worker(&pool->workers[i], pool, (size_t)page, at);
    kova_io_enter_worker(&pool->workers[0], at);
    kova_wake_check();
    for (size_t i = 1; i < pool->count; i++) {
        struct kova_io_worker *w = &pool->workers[i];
        if (pthread_create(&w->thread, NULL, kova_io_worker_main, w) != 0)
            kova_panic("the system can't start an internal I/O worker", at);
    }
#ifdef KOVA_TRACE
    if (pthread_create(&pool->hold_watch, NULL, kova_io_hold_watch, pool) != 0)
        kova_panic("can't start the internal I/O worker watchdog", at);
#endif
    errno = saved;
}

static void kova_io_suspend(struct kova_io_worker *w, struct kova_io_wait *wait, const char *at);

// Give local work a turn even if accepts remain continuously ready, or a task's disk calls never
// wait. An accept has already committed; it must not be turned into a stop error.
KOVA_FN void kova_io_after_accept(const char *at) {
    struct kova_io_worker *w = kova_io_owner;
    if (w == NULL) return;
    const int saved = errno;
    if (kova_io_current == NULL) kova_io_step(w, false);
    else {
        struct kova_io_wait turn = {.fiber = kova_io_current};
        kova_io_suspend(w, &turn, at);
    }
    errno = saved;
}

static void kova_io_suspend(struct kova_io_worker *w, struct kova_io_wait *wait, const char *at) {
    wait->armed = true;
    wait->next = w->parked;
    wait->link = &w->parked;
    if (w->parked != NULL) w->parked->link = &wait->next;
    w->parked = wait;
    if (++w->age == 0) kova_panic("internal epoll arm order overflow", at);
    wait->age = w->age;
    if (wait->until == 0) kova_io_make_ready(w, wait);
    else kova_io_set_timer(w, wait);

    if (wait->fiber != NULL) {
        wait->fiber->locals = kova_io_save_state(kova_state_here());
        kova_io_yield(wait->fiber, false);
    } else {
        while (wait->armed) kova_io_step(w, true);
    }
}

// One readiness hint or timer/stop. Retire the whole set before returning
// to the owning operation, which may retry or close any of these fds.
static void kova_io_park_fds(const int *fds, size_t count, uint32_t interests, unsigned *socket_waits,
                             const struct kova_stop *stop, uint64_t until, bool shared, const char *at) {
    const int saved = errno;
    struct kova_io_worker *w = kova_io_owner;
    struct kova_io_wait wait = {.fiber = kova_io_current, .waiter = {.owner = &w->wake, .active = true},
                                .count = count, .socket_waits = socket_waits, .interests = interests, .until = until};
    if (kova_wait_begin(&wait.waiter, stop) != 0) goto not_armed;
    if (!kova_io_arm_fds(w, &wait, fds, count, shared, at)) goto not_armed;
    if (socket_waits != NULL) __atomic_add_fetch(socket_waits, 1, __ATOMIC_RELAXED);
    kova_io_suspend(w, &wait, at);
    errno = saved;
    return;

not_armed:
    kova_wait_retire(&wait.waiter);
    errno = saved;
}

// A park that only the stop or a time ends.
static void kova_io_park_until(const struct kova_stop *stop, uint64_t until, const char *at) {
    kova_io_park_fds(NULL, 0, 0, NULL, stop, until, false, at);
}

// The epoll park of a source subscription: suspend until the dispatcher retires
// the wait, at a notification, a stop or its time.
static bool kova_io_park_source(struct kova_waiter *me, const struct kova_stop *stop, const char *at) {
    (void)stop; // The dispatcher reads the waiter's own.
    struct kova_io_wait *wait = (void *)((char *)me - offsetof(struct kova_io_wait, waiter));
    kova_io_suspend(kova_io_owner, wait, at);
    return true;
}

// `kova_park_source` on this worker. The publisher may still ring the retired
// wait until the subscription is cleared under `lock`, but never after this
// stack (or its worker's wakeup) goes away.
static void kova_io_park_notified(struct kova_word_lock *lock, struct kova_waiter **subscription, const struct kova_stop *stop, const char *at) {
    const int saved = errno;
    const struct kova_thread_state *state = kova_state_here();
    struct kova_io_wait wait = {.fiber = state->io_current, .waiter = {.owner = &state->io_owner->wake, .active = true}, .until = UINT64_MAX};
    kova_park_source(lock, subscription, &wait.waiter, stop, kova_io_park_source, at);
    errno = saved;
}

#endif

// A readiness hint for one real TCP operation (or just a stop, with fd -1).
// The caller rechecks the stock stop before retrying the syscall.
KOVA_FN bool kova_io_park(int fd, uint32_t interests, unsigned *socket_waits, const struct kova_stop *stop, const char *at) {
#ifdef KOVA_CPU_FIBERS
    if (!kova_cpu_can_park()) return false;
#else
    if (kova_io_group == NULL) return false;
#endif
    kova_io_park_fds(&fd, fd < 0 ? 0 : 1, interests, socket_waits, stop, UINT64_MAX, false, at);
    return true;
}

#ifndef KOVA_CPU_FIBERS
static void kova_io_end(struct kova_group *g) {
    if (kova_io_group != g) return;
    const char *at = "a block's wait";
    const int saved = errno;
    // The structured join retired all subscriptions, including nested groups
    // and source publications. Remote dispatchers can still be reaping the
    // last stack off-fiber. Join them before closing any of their wakeups.
    struct kova_io_pool *pool = g->io_worker->pool;
    kova_word_lock_take(&pool->lock);
    pool->quit = true;
    kova_word_lock_drop(&pool->lock);
    for (size_t i = 1; i < pool->count; i++) kova_sys_wakeup_post(&pool->workers[i].wake.wakeup);
#ifdef KOVA_TRACE
    // Deferred cancellation also wakes a reporter blocked on redirected stderr.
    if (pthread_cancel(pool->hold_watch) != 0 || pthread_join(pool->hold_watch, NULL) != 0)
        kova_panic("can't stop the internal I/O worker watchdog", at);
#endif
    for (size_t i = 1; i < pool->count; i++) {
        if (pthread_join(pool->workers[i].thread, NULL) != 0) kova_panic("can't join the internal I/O worker", at);
    }
    for (size_t i = 0; i < pool->count; i++) {
        struct kova_io_worker *w = &pool->workers[i];
        if (w->first != NULL || w->load != 0 || w->parked != NULL)
            kova_panic("internal epoll group did not drain", at);
        if (w->timers.len != 0 || w->ready.len != 0 || w->wake.pending != NULL || w->fd_count != 0)
            kova_panic("internal epoll wait indexes did not drain", at);
        while (w->stack_count != 0) kova_io_unmap_stack(w, w->stacks[--w->stack_count]);
        free(w->fds);
        free(w->timers.items);
        free(w->ready.items);
#ifdef KOVA_TRACE
        if (w->held_proc_fd >= 0) close(w->held_proc_fd);
#endif
        close(w->epoll);
        kova_sys_wakeup_close(&w->wake.wakeup);
    }
    free(pool);
    g->io_worker = NULL;
    kova_io_owner = NULL;
    kova_io_group = NULL;
    errno = saved;
}
#endif
#endif

#ifndef KOVA_IO_TASK_SITE
#define KOVA_IO_TASK_SITE(name, where) ((void)0)
#endif
