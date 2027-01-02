// A carrier runs one stack at a time. At a wait it switches back to its own
// frames before publishing the suspended stack: another thread may resume
// it immediately. A carrier keeps the slot until it chooses what runs next.

// The entry frame at the top of the 8 MiB stack. Keep it on the same
// page as the first calls: a parked stack need not fault a second page
// just to hold the scheduler's record. The stack pointer starts below it.
struct __attribute__((aligned(16))) kova_cpu_stack {
    struct kova_cpu_wake wake; // First: what the queues hold.
    struct kova_fiber_context context;
    struct kova_fiber_guard guard; // `lo` 0 for `main`'s, the system's.
    struct kova_io_locals locals;
    struct kova_stack_room asked;
    uintptr_t top;
    void (*run)(void *);
    void *job;
    struct kova_cpu_stack *free;
    bool slot, done;
};

struct kova_cpu_carrier {
    struct kova_fiber_context native;
    // What the stack that left asks for once nothing runs on it.
    struct kova_word_lock *drop;
    struct kova_waiter *note;
    struct kova_cpu_ready *next; // Has the slot already.
    // Main gives its original thread a separate dispatcher stack once.
    struct kova_fiber_guard dispatcher;
    bool ready;
};

KOVA_LOCAL(struct kova_cpu_carrier, kova_cpu_carrier)
KOVA_STATE struct kova_cpu_stack kova_cpu_main;

static struct {
    struct kova_word_lock lock;
    struct kova_cpu_stack *first;
    size_t count;
} kova_cpu_stacks;

// A stop can wake a stack from the signal service thread. New threads
// inherit its blocked signals, including the stack overflow handler's.
static sigset_t kova_cpu_mask;

static void kova_cpu_main_here(void) {
    if (pthread_sigmask(SIG_SETMASK, NULL, &kova_cpu_mask) != 0)
        kova_panic("can't read the program's signal mask", kova_caller);
    kova_cpu_on = &kova_cpu_main;
    kova_cpu_main.wake.stack = &kova_cpu_main;
}

static bool kova_cpu_can_park(void) {
    return kova_cpu_on != NULL && kova_sim_now == NULL;
}

// Whenever work could run there is a thread looking for it. Claim that
// duty under the same lock that makes work or a slot available. Only
// the looker can give it up, when it reserves work or sees none left.
static void kova_cpu_search(void *job);

static bool kova_io_work(struct kova_cpu_slots *cpu) {
    return cpu->io.first != NULL && cpu->io_running < cpu->io_limit;
}

static void kova_io_push(struct kova_cpu_slots *cpu, struct kova_cpu_ready *r) {
    r->turn = ++cpu->pushes;
    r->next = NULL;
    if (cpu->io.last != NULL) cpu->io.last->next = r;
    else cpu->io.first = r;
    cpu->io.last = r;
}

static bool kova_compute_work(struct kova_cpu_slots *cpu) {
    return cpu->running < cpu->limit && (cpu->ready.first || cpu->woken.first);
}

static bool kova_cpu_work(struct kova_cpu_slots *cpu) {
    return cpu->main != NULL || kova_io_work(cpu) || kova_compute_work(cpu);
}

// A lone wake is often a handoff. When no computation is running or I/O feeds the pool,
// waiting for a second wake can serialize a whole producer/worker loop.
static bool kova_cpu_many(struct kova_cpu_slots *cpu) {
    return (cpu->limit > 1 && (cpu->ready.first != cpu->ready.last ||
            (cpu->running < cpu->limit && cpu->woken.first &&
             (!cpu->running || cpu->io_running || cpu->io.first)))) ||
           (kova_io_work(cpu) && cpu->io.first != cpu->io.last);
}

// One carrier at a time may sleep in epoll. It can take the last I/O
// place itself: until a place comes free no such wait can run anyway.
// A timer or socket belonging to main or a computation is independent
// of that limit. The scheduler lock covers the indexes and sleep cutoff.
static struct kova_io_worker kova_poller;
static struct kova_cpu_ready kova_poll_job;
static bool kova_poll_started, kova_polling;
static uint64_t kova_poll_sleep, kova_poll_turn;
// Child stacks can outlive their group by the time it takes to leave.
// Only the opener needs the real group address to recognize its end.
static struct kova_group kova_io_child;

static bool kova_poll_wanted(struct kova_cpu_slots *cpu) {
    return !kova_polling && kova_poller.pending &&
           (kova_poller.outside_io || cpu->io_running < cpu->io_limit);
}

// A returning I/O carrier can sample events on its way to the next task.
// A wait outside the I/O places never depends on their progress.
static bool kova_poll_urgent(struct kova_cpu_slots *cpu) {
    return kova_poll_wanted(cpu) && kova_poller.outside_io;
}

static void kova_cpu_unlock(struct kova_cpu_slots *cpu) {
    // A wake can count a stack twice for a moment, before the carrier
    // that parked it returns its slot. Check demand again at dispatch.
    if (cpu->ready.first == NULL && cpu->running + cpu->woken_count <= cpu->limit &&
        __atomic_load_n(&cpu->switch_at, __ATOMIC_RELAXED) != 0)
        __atomic_store_n(&cpu->switch_at, 0, __ATOMIC_RELAXED);
    // Polling is work for the same looker, not a second thread to
    // wake when a batch has runnable stacks and more arms outstanding.
    const bool poll = kova_poll_wanted(cpu);
    const bool work = poll || kova_cpu_work(cpu);
    const bool start = work && !cpu->looking;
    if (start) cpu->looking = true;
    else if (work && cpu->nap && (kova_poll_urgent(cpu) || kova_cpu_many(cpu) ||
                                  (cpu->nap == KOVA_CPU_QUANTUM_NS && kova_compute_work(cpu)))) {
        cpu->nap = 0;
        kova_after_drop(kova_wake_word, &cpu->nap);
    }
    kova_word_lock_drop(&cpu->lock);
    if (start) kova_thread_go(kova_cpu_search, cpu, "a cpu task");
}

__attribute__((noreturn)) static void kova_cpu_entry(void);

// Linux x86-64 has 4 KiB base pages.
enum { KOVA_CPU_PAGE = 4096 };

static struct kova_cpu_stack *kova_cpu_stack_new(void (*run)(void *), void *job) {
    kova_word_lock_take(&kova_cpu_stacks.lock);
    struct kova_cpu_stack *f = kova_cpu_stacks.first;
    if (f != NULL) {
        kova_cpu_stacks.first = f->free;
        kova_cpu_stacks.count--;
    }
    kova_word_lock_drop(&kova_cpu_stacks.lock);
    if (f == NULL) {
        char *lo = kova_fiber_map(KOVA_CPU_PAGE, "a cpu task");
        f = (void *)(lo + KOVA_CPU_PAGE + KOVA_STACK_SIZE - sizeof *f);
        f->guard = (struct kova_fiber_guard){(uintptr_t)lo, KOVA_CPU_PAGE};
    }
    f->context = kova_fiber_enter((char *)f->guard.lo + KOVA_CPU_PAGE, KOVA_STACK_SIZE - sizeof *f, kova_cpu_entry);
    f->wake = (struct kova_cpu_wake){.stack = f};
    f->locals = (struct kova_io_locals){.caller = "(unknown)"};
    f->asked = (struct kova_stack_room){0};
    f->top = (uintptr_t)f;
    f->run = run;
    f->job = job;
    f->slot = true;
    f->done = false;
    return f;
}

static void kova_cpu_stack_free(struct kova_cpu_stack *f) {
    kova_word_lock_take(&kova_cpu_stacks.lock);
    const bool keep = kova_cpu_stacks.count < KOVA_THREADS_IDLE;
    if (keep) {
        f->free = kova_cpu_stacks.first;
        kova_cpu_stacks.first = f;
        kova_cpu_stacks.count++;
    }
    kova_word_lock_drop(&kova_cpu_stacks.lock);
    if (keep) return;
    munmap((void *)f->guard.lo, KOVA_CPU_PAGE + KOVA_STACK_SIZE);
}

static void kova_cpu_main_rest(void *job);
__attribute__((noreturn)) static void kova_cpu_main_thread(void) {
    // Already on the dispatcher stack: no record to pass to a new thread.
    struct kova_thread me = {.run = kova_cpu_main_rest};
    kova_thread_loop(&me);
    for (;;) pause();
}

__attribute__((noinline)) static void kova_cpu_dispatcher(struct kova_cpu_carrier *c) {
    // Remember the original bounds: after migration pthread_getattr_np
    // would describe the carrier, not the stack that entered main.
    kova_main_bounds = kova_sys_stack();
    char *lo = kova_fiber_map(KOVA_CPU_PAGE, "a cpu task");
    c->dispatcher = (struct kova_fiber_guard){(uintptr_t)lo, KOVA_CPU_PAGE};
    c->native = kova_fiber_enter(lo + KOVA_CPU_PAGE, KOVA_STACK_SIZE, kova_cpu_main_thread);
    c->ready = true;
}

// Leaves the running stack for its thread, which settles what `c` says and carries another.
__attribute__((noinline)) static void kova_cpu_leave(struct kova_cpu_stack *f) {
    struct kova_cpu_carrier *c = kova_cpu_carrier_here();
    if (!c->ready) kova_cpu_dispatcher(c);
    f->locals = kova_io_save();
    f->asked = kova_stack_asked;
    f->top = kova_stack_top;
    f->slot = kova_cpu_slot != NULL;
    kova_fiber_swap(&f->context, &c->native, f->done);
}

// What a stack that has left asked for. True: it goes on at once.
static bool kova_cpu_settle(struct kova_cpu_carrier *c, struct kova_cpu_stack *f) {
    if (f->done) {
        kova_cpu_stack_free(f);
        return false;
    }
    // Once its lock is free or its word says parked, the stack is another's.
    if (c->drop != NULL) {
        struct kova_word_lock *lock = c->drop;
        c->drop = NULL;
        struct kova_cpu_slots *cpu = kova_cpu_current();
        // Without a successor this carrier is about to reserve work
        // itself. Only wake a looker for what remains after that.
        if (lock == &cpu->lock && c->next != NULL) kova_cpu_unlock(cpu);
        else kova_word_lock_drop(lock);
        return false;
    }
    struct kova_waiter *note = c->note;
    c->note = NULL;
    uint32_t idle = KOVA_NOTE_IDLE;
    return !__atomic_compare_exchange_n(&note->note, &idle, KOVA_NOTE_PARKED, false, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE);
}

static void kova_cpu_clear(struct kova_cpu_carrier *c) {
    kova_cpu_on = NULL;
    kova_io_guard = c->dispatcher.lo != 0 ? &c->dispatcher : NULL;
    kova_stack_asked = (struct kova_stack_room){0};
}

// The stack can have changed which place it holds (main opens and
// closes I/O groups and helps CPU joins). Read it before publication.
enum kova_place { KOVA_ROOT, KOVA_COMPUTE, KOVA_IO };
static enum kova_place kova_place_of(struct kova_cpu_stack *f) {
    return f->slot ? KOVA_COMPUTE : f->locals.io_group != NULL ? KOVA_IO : KOVA_ROOT;
}

static enum kova_place kova_cpu_carry_stack(struct kova_cpu_carrier *c, struct kova_cpu_stack *f) {
    enum kova_place slot;
    const uintptr_t top = kova_stack_top;
    const struct kova_io_locals root = kova_io_save();
    do {
        kova_cpu_on = f;
        kova_io_restore(f->locals);
        kova_stack_asked = f->asked;
        kova_stack_top = f->top;
        kova_io_guard = f->guard.lo != 0 ? &f->guard : NULL;
        kova_cpu_slot = f->slot ? kova_cpu_current() : NULL;
        kova_fiber_swap(&c->native, &f->context, false);
        slot = kova_place_of(f);
    } while (kova_cpu_settle(c, f));
    kova_cpu_clear(c);
    kova_cpu_slot = NULL;
    kova_stack_top = top;
    kova_io_restore(root);
    return slot;
}

static void kova_cpu_task_loop(void *job);

static void kova_queue_stack(struct kova_cpu_slots *cpu, struct kova_cpu_stack *f) {
    if (f->slot) kova_cpu_push(cpu, &cpu->woken, &f->wake.ready);
    else if (f->locals.io_group != NULL) kova_io_push(cpu, &f->wake.ready);
    else cpu->main = &f->wake.ready;
}

static void kova_poll_notify(struct kova_waiter *me) {
    if (__atomic_exchange_n(&me->note, KOVA_NOTE_READY, __ATOMIC_ACQ_REL) == KOVA_NOTE_PARKED)
        kova_queue_stack(kova_cpu_current(), me->stack);
}

static void kova_poll_batch(struct kova_io_worker *w) {
    kova_poll_turn = kova_cpu_current()->pushes;
    for (size_t i = 0; i < w->event_count; i++) kova_io_deliver(w, w->events[i]);
    if (w->timers.len == 0) return;
    const uint64_t now = kova_sys_monotonic();
    while (w->timers.len && w->timers.items[0]->rank <= now) {
        struct kova_io_wait *wait = w->timers.items[0];
        kova_io_retire(w, wait);
        kova_poll_notify(wait->target);
    }
}

static void kova_poll_now(void) {
    kova_io_poll(&kova_poller, 0);
    kova_poll_batch(&kova_poller);
}

// Reserve under the lock. A carrier may exchange its slot for main,
// which is runnable even when every slot is taken.
static struct kova_cpu_ready *kova_cpu_reserve(struct kova_cpu_slots *cpu, enum kova_place held) {
    if (held == KOVA_COMPUTE) cpu->running--;
    if (held == KOVA_IO) cpu->io_running--;
    // Spend at most one I/O turn per event before sampling again, even
    // with a continuous backlog. An idle carrier can wait directly.
    if (held == KOVA_IO && kova_poll_wanted(cpu) && kova_cpu_work(cpu)) {
        if (kova_poller.outside_io || ++kova_poller.event_next >= kova_poller.event_count) kova_poll_now();
    }
    struct kova_cpu_ready *r = cpu->main;
    if (r != NULL) cpu->main = NULL;
    else if (kova_io_work(cpu) && (held == KOVA_IO || cpu->prefer_io || cpu->running >= cpu->limit ||
                                  (!cpu->ready.first && !cpu->woken.first))) {
        r = cpu->io.first;
        cpu->io.first = r->next;
        if (cpu->io.first == NULL) cpu->io.last = NULL;
        cpu->io_running++;
        cpu->prefer_io = false;
    } else if (cpu->running < cpu->limit) {
        r = kova_cpu_take(cpu, NULL);
        if (r != NULL) {
            cpu->running++;
            cpu->prefer_io = true;
        }
    }
    if (r == NULL && kova_poll_wanted(cpu)) {
        kova_polling = true;
        r = &kova_poll_job;
    }
    kova_cpu_unlock(cpu);
    return r;
}

static void kova_cpu_wake_stack(void *stack) {
    struct kova_cpu_slots *cpu = kova_cpu_current();
    kova_word_lock_take(&cpu->lock);
    kova_queue_stack(cpu, stack);
    // External events cannot become a local handoff. Start one carrier
    // immediately if nobody is looking; let it share the rest of a batch.
    if (!kova_cpu_can_park() && !cpu->looking && kova_cpu_work(cpu)) kova_cpu_dispatch(kova_cpu_reserve(cpu, KOVA_ROOT));
    else kova_cpu_unlock(cpu);
}

static void kova_cpu_carrier_start(void) {
    struct kova_cpu_carrier *c = kova_cpu_carrier_here();
    if (c->ready) return;
    if (pthread_sigmask(SIG_SETMASK, &kova_cpu_mask, NULL) != 0)
        kova_panic("can't restore the program's signal mask", "a cpu task");
    c->ready = true;
}

static void kova_cpu_carry(enum kova_place held, struct kova_cpu_ready *r) {
    struct kova_cpu_slots *cpu = kova_cpu_current();
    struct kova_cpu_carrier *c = kova_cpu_carrier_here();
    kova_stack_start(); // Install this thread's alternate signal stack before the first switch.
    for (;;) {
        if (r == NULL) {
            kova_word_lock_take(&cpu->lock);
            r = kova_cpu_reserve(cpu, held);
            if (r == NULL) return;
        }
        if (r == &kova_poll_job) {
            struct kova_io_worker *w = &kova_poller;
            kova_word_lock_take(&cpu->lock);
            const uint64_t until = w->timers.len ? w->timers.items[0]->rank : UINT64_MAX;
            kova_poll_sleep = until;
            kova_word_lock_drop(&cpu->lock);
            kova_io_poll(w, until);
            kova_word_lock_take(&cpu->lock);
            kova_poll_sleep = 0;
            kova_polling = false;
            kova_poll_batch(w);
            r = kova_cpu_reserve(cpu, KOVA_ROOT);
            if (r == NULL) return;
            continue;
        }
        struct kova_cpu_stack *f;
        if (r->task != NULL && !r->task->group->cpu) {
            f = kova_cpu_stack_new(kova_task_job, r->task);
            f->locals.io_group = &kova_io_child;
            f->slot = false;
        } else if (r->task != NULL) f = kova_cpu_stack_new(kova_cpu_task_loop, r->task);
        else {
            struct kova_cpu_wake *w = (struct kova_cpu_wake *)r;
            f = w->stack;
            if (f == NULL) {
                kova_baton_give(&w->granted);
                return;
            }
        }
        held = kova_cpu_carry_stack(c, f);
        r = c->next;
        c->next = NULL;
    }
}

static void kova_cpu_main_rest(void *job) {
    (void)job;
    struct kova_cpu_carrier *c = kova_cpu_carrier_here();
    struct kova_cpu_stack *f = &kova_cpu_main;
    enum kova_place slot = kova_place_of(f);
    const bool again = kova_cpu_settle(c, f);
    kova_cpu_clear(c);
    kova_cpu_slot = NULL;
    kova_stack_top = c->dispatcher.lo + KOVA_CPU_PAGE + KOVA_STACK_SIZE;
    kova_io_restore((struct kova_io_locals){.caller = "(unknown)"});
    if (again) slot = kova_cpu_carry_stack(c, f);
    struct kova_cpu_ready *r = c->next;
    c->next = NULL;
    kova_cpu_carry(slot, r);
}

static void kova_cpu_carry_given(void *r) {
    kova_cpu_carrier_start();
    kova_cpu_carry(KOVA_ROOT, r);
}

static void kova_cpu_dispatch(struct kova_cpu_ready *r) {
    kova_thread_go(kova_cpu_carry_given, r, "a cpu task");
}

__attribute__((noreturn)) static void kova_cpu_entry(void) {
    struct kova_cpu_stack *f = kova_cpu_on;
    f->run(f->job);
    f->done = true;
    kova_cpu_leave(f);
    kova_invariant_trap();
}

// Tasks that start one after another need one stack.
static void kova_cpu_task_loop(void *job) {
    struct kova_cpu_slots *cpu = kova_cpu_current();
    struct kova_task *t = job;
    for (;;) {
        const uint64_t turn = t->cpu_ready.turn;
        kova_task_run(t);
        kova_word_lock_take(&cpu->lock);
        if (turn != 0 && turn == cpu->turn) cpu->turn = 0;
        struct kova_cpu_ready *r = cpu->main == NULL ? kova_cpu_take(cpu, NULL) : NULL;
        kova_word_lock_drop(&cpu->lock);
        if (r == NULL || r->task == NULL) {
            kova_cpu_carrier_here()->next = r;
            return;
        }
        t = r->task;
    }
}

// A short handoff usually costs less than waking a thread. Let the next
// carrier take it. Sleep rather than spin, and take persistent work even
// if no carrier parks. A burst of tasks interrupts the sleep.
static void kova_cpu_search(void *job) {
    kova_cpu_carrier_start();
    struct kova_cpu_slots *cpu = job;
    kova_word_lock_take(&cpu->lock);
    uint64_t seen = cpu->pushes;
    for (;;) {
        bool work = kova_cpu_work(cpu);
        if (kova_poll_urgent(cpu) || (work && kova_cpu_many(cpu))) break;
        // Let one timed wait cover several short requests, including
        // time a handler lends its thread to a transfer. Once polling
        // starts, allow up to one quantum between checks. A burst of
        // work still interrupts the wait; at idle we retire on expiry.
        // The long wait is for I/O alone. Store the duration in the
        // futex word so a computation arriving mid-wait interrupts it.
        uint32_t wait = 50000;
        if (!cpu->ready.first && !cpu->main) {
            if (kova_poll_started && !kova_compute_work(cpu)) wait = KOVA_CPU_QUANTUM_NS;
            else if (cpu->running || cpu->io_running) wait = 300000;
        }
        cpu->nap = wait;
        const uint64_t until = kova_sys_monotonic() + wait;
        kova_word_lock_drop(&cpu->lock);
        kova_sys_address_wait_until(&cpu->nap, wait, until);
        kova_word_lock_take(&cpu->lock);
        cpu->nap = 0;
        // If the woken head has changed since the last look, carriers
        // are already serving these handoffs. Don't add another contender.
        if (cpu->main != NULL || seen == cpu->pushes) break;
        // A poll, like a queue head, must not wait through a second
        // nap just because unrelated tasks keep changing places.
        if (kova_poll_wanted(cpu) && kova_poll_turn <= seen) break;
        if (kova_io_work(cpu) && cpu->io.first->turn <= seen) break;
        if (cpu->running < cpu->limit && ((work && cpu->ready.first != NULL) ||
            (cpu->woken.first != NULL && ((struct kova_cpu_wake *)cpu->woken.first)->queued <= seen))) break;
        seen = cpu->pushes;
    }
    // Another runnable stack can win every reservation, each time
    // leaving the poll to a fresh looker. Sample before taking it.
    if (kova_poll_wanted(cpu) && kova_cpu_work(cpu)) kova_poll_now();
    cpu->looking = false;
    struct kova_cpu_ready *r = kova_cpu_reserve(cpu, KOVA_ROOT);
    if (r != NULL) kova_cpu_carry(KOVA_ROOT, r);
}

static struct kova_io_worker *kova_poll_begin(const char *at) {
    struct kova_io_worker *w = &kova_poller;
    kova_word_lock_take(&kova_cpu_current()->lock);
    if (!kova_poll_started) {
        kova_io_init_worker(w, NULL, KOVA_CPU_PAGE, at);
        kova_poll_started = true;
    }
    return w;
}

#ifdef KOVA_CHECKED_HEAP
// The shared poller outlives every group. Before checking for leaks,
// release only its empty indexes, never a socket record or a live wait.
static void kova_poll_release_idle(void) {
    struct kova_io_worker *w = &kova_poller;
    kova_word_lock_take(&kova_cpu_current()->lock);
    if (w->fd_count == 0) {
        free(w->fds);
        w->fds = NULL;
        w->fd_cap = 0;
    }
    if (w->timers.len == 0) {
        free(w->timers.items);
        w->timers = (struct kova_io_heap){0};
    }
    kova_word_lock_drop(&kova_cpu_current()->lock);
}
#endif

static void kova_poll_arm(struct kova_io_worker *w, struct kova_io_wait *wait, uint64_t until) {
    if (until != UINT64_MAX) kova_io_heap_add(&w->timers, wait, until);
    if (until < kova_poll_sleep) {
        kova_poll_sleep = 0;
        kova_post_after_drop(&w->wake.wakeup);
    }
    wait->armed = true;
    wait->outside_io = kova_io_group == NULL;
    w->pending++;
    if (wait->outside_io) w->outside_io++;
    // The carrier about to park will reserve work (including polling).
    // If a notification won already, this stack disarms before returning.
    kova_word_lock_drop(&kova_cpu_current()->lock);
}

static void kova_poll_disarm(struct kova_io_worker *w, struct kova_io_wait *wait) {
    kova_word_lock_take(&kova_cpu_current()->lock);
    if (wait->armed) kova_io_retire(w, wait);
    kova_word_lock_drop(&kova_cpu_current()->lock);
}

static void kova_stack_suspend(struct kova_waiter *me) {
    kova_park_check();
    kova_cpu_carrier_here()->note = me;
    kova_cpu_leave(me->stack);
}

static void kova_stack_timed(struct kova_waiter *me, uint64_t until, const char *at) {
    struct kova_io_wait timer = {.target = me};
    struct kova_io_worker *w = kova_poll_begin(at);
    kova_poll_arm(w, &timer, until);
    kova_stack_suspend(me);
    kova_poll_disarm(w, &timer);
}

// Read the deadline after subscribing: a request before registration can
// start a grace period without waking us. Later requests find our link.
static bool kova_cpu_park_source(struct kova_waiter *me, const struct kova_stop *stop, const char *at) {
    const uint64_t until = kova_stop_until(stop);
    if (until == UINT64_MAX) kova_stack_suspend(me);
    else kova_stack_timed(me, until, at);
    return false;
}

static bool kova_cpu_park_notified(struct kova_word_lock *lock, struct kova_waiter **subscription, const struct kova_stop *stop, const char *at) {
    if (!kova_cpu_can_park()) return false;
    struct kova_waiter me = {.stack = kova_cpu_on, .note = KOVA_NOTE_IDLE};
    kova_park_source(lock, subscription, &me, stop, kova_cpu_park_source, at);
    return true;
}

// Parks the running stack, already known to what will wake it, once `lock` is dropped.
static void kova_cpu_park_dropping(struct kova_word_lock *lock) {
    struct kova_cpu_stack *f = kova_cpu_on;
    f->slot = kova_cpu_slot != NULL;
    kova_cpu_carrier_here()->drop = lock;
    kova_cpu_leave(f);
}

// Gives the slot to `next`, which the caller took, and waits for another behind the rest.
static void kova_cpu_yield_to(struct kova_cpu_slots *cpu, struct kova_cpu_ready *next) {
    struct kova_cpu_stack *f = kova_cpu_on;
    kova_cpu_push(cpu, &cpu->woken, &f->wake.ready);
    __atomic_store_n(&cpu->switch_at, kova_sys_monotonic() + KOVA_CPU_QUANTUM_NS, __ATOMIC_RELAXED);
    kova_cpu_carrier_here()->next = next;
    kova_cpu_park_dropping(&cpu->lock);
}

static struct kova_cpu_wake *kova_cpu_stack_wake(struct kova_cpu_stack *f) {
    return &f->wake;
}

static void kova_cpu_join_stack(void (*run)(void *), void *job) {
    struct kova_cpu_stack *apart = kova_cpu_stack_new(run, job);
    struct kova_cpu_slots *cpu = kova_cpu_current();
    kova_word_lock_take(&cpu->lock);
    kova_cpu_push(cpu, &cpu->woken, &apart->wake.ready);
    kova_cpu_park_dropping(&cpu->lock);
}

// I/O places belong to stacks, not particular threads. Main takes the
// first for the extent of its outer group. Its children enter through
// the same queue as a stack woken by the poller or another task.
KOVA_FN void kova_io_open(struct kova_group *g, bool real_io, const char *at) {
    if (!real_io) {
        if (g->world != NULL && kova_io_group != NULL)
            kova_panic("simulated taskgroup in the internal epoll slice", at);
        return;
    }
    if (kova_io_group == NULL) {
        if (kova_sim_now != NULL) return;
        if (kova_task_now != NULL && !kova_cpu_can_park()) return;
        if (kova_cpu_on == NULL) kova_cpu_main_here();
        struct kova_cpu_slots *cpu = kova_cpu_current();
        kova_word_lock_take(&cpu->lock);
        size_t n = kova_usable_cpus();
        cpu->io_limit = n < KOVA_IO_MAX_WORKERS ? n : KOVA_IO_MAX_WORKERS;
        if (kova_cpu_slot == NULL) {
            cpu->io_running++;
            kova_io_group = g;
        }
        kova_word_lock_drop(&cpu->lock);
    }
    g->io_worker = &kova_poller;
}

static void kova_io_end(struct kova_group *g) {
    if (kova_io_group != g) return;
    kova_io_group = NULL;
    struct kova_cpu_slots *cpu = kova_cpu_current();
    kova_word_lock_take(&cpu->lock);
    cpu->io_running--;
    kova_cpu_unlock(cpu);
}

static void kova_io_enqueue(struct kova_task *t, const char *at) {
    (void)at;
    struct kova_cpu_slots *cpu = kova_cpu_current();
    t->cpu_ready.task = t;
    kova_word_lock_take(&cpu->lock);
    kova_io_push(cpu, &t->cpu_ready);
    kova_cpu_unlock(cpu);
}

// A quick transfer can reclaim the last place before the looker runs,
// every time. As for ready accepts, sample events even with no queue.
static void kova_io_turn_locked(struct kova_cpu_slots *cpu) {
    const bool room = cpu->io_running <= cpu->io_limit;
    if (room && !cpu->io.first && !kova_polling && kova_poller.pending) kova_poll_now();
    if (room && !cpu->io.first) kova_cpu_unlock(cpu);
    else {
        kova_io_push(cpu, &kova_cpu_on->wake.ready);
        kova_cpu_park_dropping(&cpu->lock);
    }
}

KOVA_FN void kova_io_after_accept(const char *at) {
    (void)at;
    if (kova_io_group == NULL) return;
    const int saved = errno;
    struct kova_cpu_slots *cpu = kova_cpu_current();
    kova_word_lock_take(&cpu->lock);
    kova_io_turn_locked(cpu);
    errno = saved;
}

static void kova_io_park_notified(struct kova_word_lock *lock, struct kova_waiter **subscription,
                                  const struct kova_stop *stop, const char *at) {
    const int saved = errno;
    if (!kova_cpu_park_notified(lock, subscription, stop, at)) kova_invariant_trap();
    errno = saved;
}

// Register for the current level, not an edge since the failed syscall.
// Stop, time and readiness all exchange the same sticky note. The poll
// lock keeps the arms alive until the resumed operation has removed them;
// events still in the kernel batch contain only generation numbers.
static void kova_io_park_fds(const int *fds, size_t count, uint32_t interests, unsigned *socket_waits,
                             const struct kova_stop *stop, uint64_t until, bool shared, const char *at) {
    const int saved = errno;
    struct kova_waiter me = {.stack = kova_cpu_on, .note = KOVA_NOTE_IDLE};
    if (kova_wait_begin(&me, stop) == 0) {
        const uint64_t due = kova_stop_until(stop);
        struct kova_io_wait wait = {.target = &me, .count = count, .socket_waits = socket_waits, .interests = interests};
        struct kova_io_worker *w = kova_poll_begin(at);
        if (kova_io_arm_fds(w, &wait, fds, count, shared, at)) {
            if (socket_waits != NULL) __atomic_add_fetch(socket_waits, 1, __ATOMIC_RELAXED);
            kova_poll_arm(w, &wait, due < until ? due : until);
            kova_stack_suspend(&me);
            kova_poll_disarm(w, &wait);
            if (socket_waits != NULL) __atomic_sub_fetch(socket_waits, 1, __ATOMIC_RELAXED);
        } else kova_word_lock_drop(&kova_cpu_current()->lock);
    }
    kova_wait_end(&me);
    errno = saved;
}

static void kova_io_park_until(const struct kova_stop *stop, uint64_t until, const char *at) {
    while (kova_stop_reason(stop) == 0 && kova_sys_monotonic() < until)
        kova_io_park_fds(NULL, 0, 0, NULL, stop, until, false, at);
}

static void kova_poll_close(int fd, const char *at) {
    struct kova_cpu_slots *cpu = kova_cpu_current();
    kova_word_lock_take(&cpu->lock);
    struct kova_io_fd *record = kova_io_find_fd(&kova_poller, fd);
    if (record != NULL) kova_io_sync_fd(&kova_poller, record, false, at);
    kova_word_lock_drop(&cpu->lock);
}
