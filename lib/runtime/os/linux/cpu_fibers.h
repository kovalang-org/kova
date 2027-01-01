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
    return kova_cpu_on != NULL && kova_io_group == NULL && kova_sim_now == NULL;
}

// Whenever work could run there is a thread looking for it. Claim that
// duty under the same lock that makes work or a slot available. Only
// the looker can give it up, when it reserves work or sees none left.
static void kova_cpu_search(void *job);

static bool kova_cpu_work(struct kova_cpu_slots *cpu) {
    return cpu->main != NULL || (cpu->running < cpu->limit && (cpu->ready.first != NULL || cpu->woken.first != NULL));
}

static bool kova_cpu_many(struct kova_cpu_slots *cpu) {
    return cpu->limit > 1 && cpu->ready.first != cpu->ready.last;
}

static void kova_cpu_unlock(struct kova_cpu_slots *cpu) {
    // A wake can count a stack twice for a moment, before the carrier
    // that parked it returns its slot. Check demand again at dispatch.
    if (cpu->ready.first == NULL && cpu->running + cpu->woken_count <= cpu->limit &&
        __atomic_load_n(&cpu->switch_at, __ATOMIC_RELAXED) != 0)
        __atomic_store_n(&cpu->switch_at, 0, __ATOMIC_RELAXED);
    const bool work = kova_cpu_work(cpu);
    const bool start = work && !cpu->looking;
    if (start) cpu->looking = true;
    else if (work && cpu->nap && kova_cpu_many(cpu)) {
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
    struct kova_thread *me = kova_alloc(sizeof *me, "a cpu task");
    *me = (struct kova_thread){.run = kova_cpu_main_rest};
    kova_thread_main(me);
    for (;;) pause();
}

// Leaves the running stack for its thread, which settles what `c` says and carries another.
__attribute__((noinline)) static void kova_cpu_leave(struct kova_cpu_stack *f) {
    struct kova_cpu_carrier *c = kova_cpu_carrier_here();
    if (!c->ready) {
        // Remember the original bounds: after migration pthread_getattr_np
        // would describe the carrier, not the stack that entered main.
        kova_main_bounds = kova_sys_stack();
        char *lo = kova_fiber_map(KOVA_CPU_PAGE, "a cpu task");
        c->dispatcher = (struct kova_fiber_guard){(uintptr_t)lo, KOVA_CPU_PAGE};
        c->native = kova_fiber_enter(lo + KOVA_CPU_PAGE, KOVA_STACK_SIZE, kova_cpu_main_thread);
        c->ready = true;
    }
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
        if (lock == &cpu->lock) kova_cpu_unlock(cpu);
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

// Runs `f` until it leaves. True if it left with a slot, which is then this thread's.
static bool kova_cpu_carry_stack(struct kova_cpu_carrier *c, struct kova_cpu_stack *f) {
    bool slot;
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
        slot = f->slot;
    } while (kova_cpu_settle(c, f));
    kova_cpu_clear(c);
    kova_cpu_slot = NULL;
    kova_stack_top = top;
    kova_io_restore(root);
    return slot;
}

static void kova_cpu_task_loop(void *job);

// Reserve under the lock. A carrier may exchange its slot for main,
// which is runnable even when every slot is taken.
static struct kova_cpu_ready *kova_cpu_reserve(struct kova_cpu_slots *cpu, bool held) {
    struct kova_cpu_ready *r = cpu->main;
    if (held) cpu->running--;
    if (r != NULL) cpu->main = NULL;
    else if (cpu->running < cpu->limit) {
        r = kova_cpu_take(cpu, NULL);
        if (r != NULL) cpu->running++;
    }
    kova_cpu_unlock(cpu);
    return r;
}

static void kova_cpu_wake_stack(void *stack) {
    struct kova_cpu_slots *cpu = kova_cpu_current();
    struct kova_cpu_stack *f = stack;
    kova_word_lock_take(&cpu->lock);
    if (f->slot) kova_cpu_push(cpu, &cpu->woken, &f->wake.ready);
    else cpu->main = &f->wake.ready;
    // A wake from outside the CPU scheduler (such as an I/O worker)
    // cannot turn into a local handoff. Reserve for it right away.
    if (!kova_cpu_can_park() && kova_cpu_work(cpu)) kova_cpu_dispatch(kova_cpu_reserve(cpu, false));
    else kova_cpu_unlock(cpu);
}

static void kova_cpu_carrier_start(void) {
    struct kova_cpu_carrier *c = kova_cpu_carrier_here();
    if (c->ready) return;
    if (pthread_sigmask(SIG_SETMASK, &kova_cpu_mask, NULL) != 0)
        kova_panic("can't restore the program's signal mask", "a cpu task");
    c->ready = true;
}

static void kova_cpu_carry(bool held, struct kova_cpu_ready *r) {
    struct kova_cpu_slots *cpu = kova_cpu_current();
    struct kova_cpu_carrier *c = kova_cpu_carrier_here();
    kova_stack_start(); // Install this thread's alternate signal stack before the first switch.
    for (;;) {
        if (r == NULL) {
            kova_word_lock_take(&cpu->lock);
            r = kova_cpu_reserve(cpu, held);
            if (r == NULL) return;
        }
        struct kova_cpu_stack *f;
        if (r->task != NULL) f = kova_cpu_stack_new(kova_cpu_task_loop, r->task);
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
    bool slot = f->slot;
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
    kova_cpu_carry(true, r);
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
        if (work && kova_cpu_many(cpu)) break;
        cpu->nap = 1;
        // A busy carrier and only handoffs: let it reuse a hot lock
        // rather than sending another thread to contend for it.
        const uint64_t wait = cpu->running && !cpu->ready.first && !cpu->main ? 300000 : 50000;
        kova_word_lock_drop(&cpu->lock);
        kova_sys_address_wait_until(&cpu->nap, 1, kova_sys_monotonic() + wait);
        kova_word_lock_take(&cpu->lock);
        cpu->nap = 0;
        // If the woken head has changed since the last look, carriers
        // are already serving these handoffs. Don't add another contender.
        if (cpu->main != NULL || seen == cpu->pushes) break;
        if (cpu->running < cpu->limit && ((work && cpu->ready.first != NULL) ||
            (cpu->woken.first != NULL && ((struct kova_cpu_wake *)cpu->woken.first)->queued <= seen))) break;
        seen = cpu->pushes;
    }
    cpu->looking = false;
    struct kova_cpu_ready *r = kova_cpu_reserve(cpu, false);
    if (r != NULL) kova_cpu_carry(false, r);
}

// `kova_park_source` on this stack.
static bool kova_cpu_park_source(struct kova_waiter *me, const struct kova_stop *stop, const char *at) {
    (void)at;
    // A request before registration can start a grace period without
    // waking us. Retry on the timed path. Later requests find our link.
    if (kova_stop_until(stop) != UINT64_MAX) return false;
    kova_park_check();
    kova_cpu_carrier_here()->note = me;
    kova_cpu_leave(me->stack);
    return false;
}

// False: the wait has a deadline, which only a thread's own sleep has here.
static bool kova_cpu_park_notified(struct kova_word_lock *lock, struct kova_waiter **subscription, const struct kova_stop *stop, const char *at) {
    if (!kova_cpu_can_park() || kova_stop_until(stop) != UINT64_MAX) return false;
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
