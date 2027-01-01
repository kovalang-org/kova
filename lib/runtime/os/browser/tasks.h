// Tasks on a page: the transport of `os/sys.h`'s "Tasks that suspend", on its one thread. The other half is
// JavaScript's, `tasks.mjs`.
//
// A task that waits has its stack suspended by the browser (WebAssembly's JavaScript Promise Integration, JSPI):
// `main`'s call, and each of `kova_page_task`, is a call whose result is a promise, and the import `suspend` holds it
// until JavaScript lets it go on. A program that never waits has none of it, and runs in a browser without.
//
// **One runs at a time, and names the next.** A stack that has to wait takes the next one that can run from the
// queues here and gives it to JavaScript with its own, so no more than one is ever on its way: a wake only puts a
// wait into the inbox, and what a panic leaves behind can't go on by itself. Where none is left, this chain ends,
// and the page has its thread until it calls `kova_page_turn`: at a timer or a turn that was asked for,
// or until JavaScript gives an answer (`kova_page_came`).
//
// **The page gets a turn after 8 ms.** Two tasks that only wake each other would never leave the browser's queue of
// promises, which comes before all it has to draw and to answer. So a chain that has run that long asks for a turn
// and ends. That is looked at as a task waits, ends, locks or asks whether it has stopped, and before a block's `}`
// runs one of its tasks: a task that does none of these holds the page as long as it runs.
//
// **A stack has two parts.** The browser keeps the calls, about 1 MB for each stack, and the size is its own. What
// has an address, C's and Kova's locals alike, is in linear memory, on a block of `KOVA_PAGE_STACK` bytes, whose top
// `__stack_pointer` is given at each switch. While no task runs that is `main`'s again: the page may call into the
// program meanwhile, and such a call works below `main`'s frames and is over before `main` goes on.
//
// Such a block has nothing below it that traps. So in a program that has these functions the linker lets each of
// Kova's compare what it takes with `kova_stack_end` first, which leaves `KOVA_PAGE_SPARE` bytes for the C they call.

enum {
    // The most that may wait at once. Firefox gives all programs of a page 1,960 stacks and then refuses, and in
    // Chrome the page dies at some 14,000, so the program ends by a panic before.
    KOVA_PAGE_STACKS = 1500,
    // Stacks kept for the next tasks: a new one costs more than the rest of a spawn.
    KOVA_PAGE_IDLE = 16,
    // The most tasks that stand in each other's `}` on one stack (`kova_io_help`).
    KOVA_PAGE_NESTED = 64,
    // A call of the page's starts while fewer stacks than this are in use, so that the calls that run have the rest for
    // their tasks. More calls wait to start.
    KOVA_PAGE_CALLS = 1000,
    // How far `kova_io_help` looks into the queue for its group's next task.
    KOVA_PAGE_AHEAD = 1000,
};

#define KOVA_PAGE_TURN_NS UINT64_C(8000000)
// What a stack has left where it takes one more task: 128 KiB for Kova's locals, the least that a task has, and C's.
#define KOVA_PAGE_HELP (((size_t)128 << 10) + KOVA_PAGE_SPARE)
// At the end of a task's stack, as long as nothing went past that.
#define KOVA_PAGE_MARK UINT64_C(0x6b6f766173746163)

// Whether nothing but the program itself can wake what waits in it. C can have the page call it at any time.
#ifdef __EMSCRIPTEN__
#define KOVA_PAGE_ALONE 0
#else
#define KOVA_PAGE_ALONE 1
#endif

struct kova_page_stack {
    uintptr_t low; // First: Emscripten reads it when switching stacks.
    struct kova_io_locals locals;
    struct kova_page_stack *next; // In the queue of those that can go on, or of the idle.
    struct kova_task *job;        // What it starts with as it runs.
    uintptr_t sp;
};

struct kova_page_wait {
    struct kova_waiter waiter; // First: one's address is the other's.
    struct kova_page_stack *stack;
    // `until` is the sleep's own time. `due` is that or its stop's, whichever is sooner, and what the list of timers
    // is ordered by; it is `UINT64_MAX`, and not in the list, without either.
    uint64_t until, due;
    struct kova_page_wait *before, *after;
};

struct kova_io_worker {
    struct kova_wait_wake wake;
    struct kova_task *first, *last;               // To start.
    struct kova_page_stack *ready, *ready_last;   // To go on.
    struct kova_page_stack *idle;
    struct kova_page_wait *timers, *timers_last;  // The soonest first.
    size_t stacks, idles;
    uint64_t turn_end, read, alarm; // `alarm`: when JavaScript's timer comes; 0 for none.
    unsigned unread;                // How many looks at the time may be left out.
    uintptr_t base;                 // The stack pointer for the page's calls.
    size_t outside;                 // How many wait for something of JavaScript's (`kova_sys_js_wait`).
    // `running`: a chain is, and looks at the queues before it ends. `asked`: a turn is on its way.
    bool running, asked, over, started;
};

#ifndef __EMSCRIPTEN__
#define KOVA_PAGE_EXPORT(name) __attribute__((export_name(#name), weak))
// From JavaScript, in the module "kova" (`os/browser/system.h`).
#define KOVA_JS(name) __attribute__((import_module("kova"), import_name(#name))) extern
// Holds the caller's stack, `stack`, until it is named by another's `next`, and lets that go on or, if it is new,
// calls `kova_page_task` with it. NULL: none can.
KOVA_JS(suspend) void kova_js_suspend(struct kova_page_stack *stack, struct kova_page_stack *next);
// Has `kova_page_turn` called once the page has had a turn.
KOVA_JS(turn) void kova_js_turn(void);
// Has it called after `ms` instead of at the time asked for before. Zero cancels it.
KOVA_JS(timer) void kova_js_timer(double ms);
// A call that the page waits for has ended.
KOVA_JS(ended) void kova_js_ended(void *call);
#undef KOVA_JS
#define KOVA_JS_SUSPEND(stack, next) do { \
    KOVA_REACHES(kova_page_begin); \
    KOVA_REACHES(kova_page_overflow); \
    KOVA_REACHES(kova_page_task); \
    KOVA_REACHES(kova_page_turn); \
    kova_js_suspend(stack, next); \
} while (0)
#else
// Beside C they are `emscripten.js`'s, which gets by address what it calls: Emscripten would keep an export in every
// program with C.
#define KOVA_PAGE_EXPORT(name) static
struct kova_page_stack;
extern void kova_js_suspend(struct kova_page_stack *stack, struct kova_page_stack *next,
                            struct kova_page_stack *(*task)(struct kova_page_stack *), struct kova_page_stack *(*turn)(int));
extern void kova_js_limits(struct kova_page_stack *top, int fresh);
extern void kova_js_turn(void);
extern void kova_js_timer(double ms);
// Has `kova_page_turn` called before the page is drawn next.
extern void kova_js_frame(void);
#define KOVA_JS_SUSPEND(stack, next) kova_js_suspend(stack, next, kova_page_task, kova_page_turn)
#endif

enum { KOVA_PAGE_ASKED, KOVA_PAGE_TIMER, KOVA_PAGE_FRAME };

// To JavaScript: an export only of a program that can wait.
KOVA_PAGE_EXPORT(kova_page_begin) void kova_page_begin(void);
KOVA_PAGE_EXPORT(kova_page_task) struct kova_page_stack *kova_page_task(struct kova_page_stack *s);
KOVA_PAGE_EXPORT(kova_page_turn) struct kova_page_stack *kova_page_turn(int why);

KOVA_STATE struct kova_page_stack kova_page_main;
// `kova_page_now`: the running stack; NULL while the page runs, and what it calls, which can't wait.
#ifdef __EMSCRIPTEN__
KOVA_STATE struct kova_io_worker kova_page = {.running = true};
KOVA_STATE struct kova_page_stack *kova_page_now = &kova_page_main;
#else
KOVA_STATE struct kova_io_worker kova_page;
KOVA_STATE struct kova_page_stack *kova_page_now;
#endif

// ── The queues ──────────────────────────────────────────────────────────────────────────────
static void kova_page_ask(void) {
    if (kova_page.asked) return;
    kova_page.asked = true;
    kova_js_turn();
}

static void kova_page_untime(struct kova_page_wait *w) {
    if (w->due == UINT64_MAX) return;
    *(w->before != NULL ? &w->before->after : &kova_page.timers) = w->after;
    *(w->after != NULL ? &w->after->before : &kova_page.timers_last) = w->before;
    w->due = UINT64_MAX;
}

// Mostly the latest so far, as one span is used again and again.
static void kova_page_time(struct kova_page_wait *w) {
    kova_page_untime(w);
    const uint64_t stop = kova_stop_until(w->waiter.stop), due = stop < w->until ? stop : w->until;
    if (due == UINT64_MAX) return;
    struct kova_page_wait *before = kova_page.timers_last;
    while (before != NULL && before->due > due) before = before->before;
    w->due = due;
    w->before = before;
    w->after = before != NULL ? before->after : kova_page.timers;
    *(before != NULL ? &before->after : &kova_page.timers) = w;
    *(w->after != NULL ? &w->after->before : &kova_page.timers_last) = w;
}

static void kova_page_push(struct kova_page_stack *s) {
    s->next = NULL;
    if (kova_page.ready != NULL) kova_page.ready_last->next = s;
    else kova_page.ready = s;
    kova_page.ready_last = s;
}

// Its wait is over.
static void kova_page_ready(struct kova_page_wait *w) {
    kova_page_untime(w);
    kova_wait_retire(&w->waiter);
    kova_page_push(w->stack);
}

// In the order they were woken, as the inbox has the last first.
static void kova_page_take_woken(void) {
    struct kova_page_wait *order = NULL;
    for (struct kova_waiter *woken; (woken = kova_page.wake.pending) != NULL;) {
        kova_wake_unlink(woken);
        struct kova_page_wait *w = (void *)woken;
        if (woken->notified || kova_stop_reason(woken->stop) != 0) {
            kova_page_untime(w);
            w->after = order;
            order = w;
        } else {
            kova_page_time(w);
        }
    }
    while (order != NULL) {
        struct kova_page_wait *w = order;
        order = w->after;
        kova_page_ready(w);
    }
}

static void kova_page_read_clock(void) {
    const uint64_t now = kova_sys_monotonic();
    while (kova_page.timers != NULL && kova_page.timers->due <= now) kova_page_ready(kova_page.timers);
    // A look costs as much as a switch. So after eight quick switches, and after each if they aren't.
    kova_page.unread = now - kova_page.read < 1000000 ? 7 : 0;
    kova_page.read = now;
    if (kova_page.turn_end == 0) kova_page.turn_end = now + KOVA_PAGE_TURN_NS;
    if (now >= kova_page.turn_end) kova_page.over = true;
}

static bool kova_page_turn_over(void) {
    if (kova_page.over) return true;
    if (kova_page.unread != 0) kova_page.unread--;
    else kova_page_read_clock();
    return kova_page.over;
}

static bool kova_page_none(void) {
    return kova_page.first == NULL && kova_page.ready == NULL;
}

#ifdef __EMSCRIPTEN__
// Those that wait until the page is drawn next, by `after`.
KOVA_STATE struct kova_page_wait *kova_page_frame;

static bool kova_page_calls(void) {
    return kova_page_now == NULL;
}

static void kova_page_draws(void) {
    for (struct kova_page_wait *w; (w = kova_page_frame) != NULL;) {
        kova_page_frame = w->after;
        kova_page_ready(w);
    }
}
#endif

// ── The stacks ──────────────────────────────────────────────────────────────────────────────
static struct kova_page_stack *kova_page_stack_new(const char *at) {
    if (kova_page.stacks == KOVA_PAGE_STACKS)
        kova_panic("1,500 tasks wait already, the most that a page can hold: start fewer at once, as by `limit: n` on the `taskgroup`", at);
    void *low = kova_sys_alloc_aligned(KOVA_PAGE_STACK, 16);
    if (low == NULL) kova_panic("out of memory for a task's stack", at);
    // Its record is the block's last bytes.
    const uintptr_t top = ((uintptr_t)low + KOVA_PAGE_STACK - sizeof(struct kova_page_stack)) & ~(uintptr_t)15;
    struct kova_page_stack *s = (void *)top;
    *s = (struct kova_page_stack){.low = (uintptr_t)low};
    *(uint64_t *)low = KOVA_PAGE_MARK;
    kova_page.stacks++;
    return s;
}

// Kova's functions look before they take a frame, and C's don't: one that took more than was left is found here.
static void kova_page_check(const struct kova_page_stack *s) {
    if (s->low != 0 && *(const uint64_t *)s->low != KOVA_PAGE_MARK)
        kova_panic("stack overflow: C that a task calls has 256 KiB with it, and used more", s->locals.caller);
}

// Set by the first call that the page waits for: puts the next of those into the empty queue of tasks to start. So no other
// program has that code.
KOVA_STATE void (*volatile kova_page_calls_next)(bool own);

// What runs next, NULL if nothing can or the page's turn has come. `own`: the caller's stack, whose task has ended,
// and which takes the next task to start; else NULL.
static struct kova_page_stack *kova_page_next(struct kova_page_stack *own) {
    kova_park_check();
    kova_page_take_woken();
    if (kova_page_calls_next != NULL && kova_page.first == NULL) kova_page_calls_next(own != NULL);
    if (kova_page_none()) {
        if (kova_page.timers != NULL) kova_page_read_clock();
        if (kova_page_none()) {
            kova_page.running = false;
            if (kova_page.timers != NULL) {
                if (kova_page.timers->due == kova_page.alarm) return NULL;
                kova_page.alarm = kova_page.timers->due;
                kova_js_timer((double)(kova_page.alarm - kova_page.read) / 1e6);
            } else if (KOVA_PAGE_ALONE && kova_page_main.next == &kova_page_main && kova_page.outside == 0) {
                // Only the program itself can wake what waits: the page calls nothing of a program with a `main`.
                kova_panic("a deadlock: every task waits for another, so none can go on", kova_page_main.locals.caller);
            }
            return NULL;
        }
    }
    if (kova_page_turn_over()) {
        kova_page.running = false;
        kova_page_ask();
        return NULL;
    }
    // By turns: neither those that are woken again and again nor those that are spawned hold up the other.
    if (kova_page.first != NULL && (kova_page.ready == NULL || !kova_page.started)) {
        kova_page.started = true;
        struct kova_task *t = kova_page.first;
        kova_page.first = t->queued;
        t->queued = NULL;
        struct kova_page_stack *s = own;
        if (s == NULL && (s = kova_page.idle) != NULL) {
            kova_page.idle = s->next;
            kova_page.idles--;
        }
        if (s == NULL) s = kova_page_stack_new(t->at);
        s->job = t;
        return s;
    }
    kova_page.started = false;
    struct kova_page_stack *s = kova_page.ready;
    kova_page.ready = s->next;
    s->next = NULL;
    return s;
}

static void kova_page_enter(struct kova_page_stack *s) {
    kova_page_now = s;
    kova_stack_end = s->low == 0 ? 0 : s->low + KOVA_PAGE_SPARE;
}

static void kova_page_leave(void) {
    kova_page_now = NULL;
    kova_stack_end = 0;
    // What the page calls meanwhile is no task, and holds no lock.
    kova_io_restore((struct kova_io_locals){.caller = "(unknown)"});
}

// Gives the thread to `next` until another gives it back to `s`, the running stack.
__attribute__((noinline)) static void kova_page_switch(struct kova_page_stack *s, struct kova_page_stack *next) {
    s->locals = kova_io_save();
    s->sp = kova_stack_pointer();
    kova_page_leave();
    kova_page_check(s);
    if (s == &kova_page_main) kova_page.base = s->sp;
    else {
#ifdef __EMSCRIPTEN__
        kova_js_limits(NULL, 0);
#endif
        kova_stack_pointer_set(kova_page.base);
    }
    KOVA_JS_SUSPEND(s, next);
#ifdef __EMSCRIPTEN__
    if (s != &kova_page_main) kova_js_limits(s, 0);
#endif
    kova_stack_pointer_set(s->sp);
    kova_page_enter(s);
    kova_io_restore(s->locals);
}

// Runs one task after the other on `s`, until none is left for it. Returns the page's stack pointer,
// which may have changed while `s` waited. Called from assembly, as is kova_page_finish.
uintptr_t kova_page_run(struct kova_page_stack *s, uintptr_t base) {
    kova_page.base = base;
    for (;;) {
        kova_page_enter(s);
        struct kova_task *t = s->job;
        kova_io_restore((struct kova_io_locals){.caller = t->at});
        kova_task_run(t);
        kova_page_check(s);
        struct kova_page_stack *next = kova_page_next(s);
        if (next == s) continue;
        if (kova_page.idles == KOVA_PAGE_IDLE) {
            s->next = next;
            return kova_page.base;
        }
        s->next = kova_page.idle;
        kova_page.idle = s;
        kova_page.idles++;
        kova_page_switch(s, next);
    }
}

// ── What JavaScript calls ───────────────────────────────────────────────────────────────────
// Before `main`'s call, if that is one that can be suspended. A library's is not, nor are the calls to its functions.
// Beside C `main` always is.
#ifndef __EMSCRIPTEN__
void kova_page_begin(void) {
    kova_page_now = &kova_page_main;
    kova_page.running = true;
}
#endif

// Back on the page's stack, give what goes on after this task.
struct kova_page_stack *kova_page_finish(struct kova_page_stack *s) {
    struct kova_page_stack *next = s->next;
    kova_page_leave();
    // Another at its address would take its limits.
    kova_stack_asked = (struct kova_stack_room){0};
    kova_sys_unmap((void *)s->low, KOVA_PAGE_STACK);
    kova_page.stacks--;
    return next;
}

// The page's stack is shared by all these calls. Keep nothing on it across a suspension, not even
// a spill of `s` at -O0. A new stack starts at the address of its record (kova_page_stack_new).
__attribute__((naked)) struct kova_page_stack *kova_page_task(struct kova_page_stack *s) {
    KOVA_STACK_RUN(kova_page_run, kova_page_finish);
}

// The page had the turn it was asked for, the time has come, or it draws next: gives what runs now, or NULL.
struct kova_page_stack *kova_page_turn(int why) {
    if (why == KOVA_PAGE_TIMER) kova_page.alarm = 0;
    else if (why == KOVA_PAGE_ASKED) kova_page.asked = false;
#ifdef __EMSCRIPTEN__
    else kova_page_draws();
#endif
    if (kova_page.running) return NULL;
    kova_page.running = true;
    kova_page.over = false;
    kova_page.turn_end = 0;
    kova_page_read_clock();
    return kova_page_next(NULL);
}

// Set by the first task or wait: what asks whether it has stopped, as each write does, brings the rest of this file into
// no program that has neither. Volatile, or the C compiler sees that there is one function, and calls that.
KOVA_STATE void (*volatile kova_page_others)(void);

static void kova_page_let_others(void) {
    struct kova_page_stack *s = kova_page_now;
    if (s == NULL || !kova_page_turn_over()) return;
    kova_page_push(s);
    kova_page_switch(s, kova_page_next(NULL));
}

// ── What `os/sys.h` asks for ────────────────────────────────────────────────────────────────
static void kova_page_cpu_start(void *self, void *job) {
    (void)self;
    kova_io_enqueue(job, kova_caller);
}

// A `cpu` block's tasks take the same queue: there is one thread.
KOVA_SYS void kova_io_open(struct kova_group *g, bool real_io, const char *at) {
    (void)at;
    if (g->world != NULL) return;
    g->io_worker = &kova_page;
    if (!real_io) g->start = kova_page_cpu_start;
}

KOVA_SYS void kova_io_enqueue(struct kova_task *t, const char *at) {
    (void)at;
    kova_page_others = kova_page_let_others;
    t->queued = NULL;
    if (kova_page.first != NULL) kova_page.last->queued = t;
    else kova_page.first = t;
    kova_page.last = t;
    // Outside a chain the page made the call, whose `}` runs all of its tasks: none is left for a turn.
}

// A task runs on the stack of its block's `}` where that has room: for the locals in memory `KOVA_PAGE_HELP` bytes,
// and for the calls, whose part nobody can measure, as many of them within each other as fit by far. Its turn's
// number, which only slots use, is how many it stands in. In a call by the page, whose `}` can't wait, all of them do.
KOVA_SYS struct kova_task *kova_io_help(struct kova_group *g) {
    const struct kova_task *outer = kova_task_now;
    const uint64_t depth = outer == NULL ? 1 : outer->cpu_ready.turn + 1;
    const bool waits = kova_page_now != NULL;
    if (waits && (depth > KOVA_PAGE_NESTED || kova_stack_left(kova_stack_pointer()) < KOVA_PAGE_HELP)) return NULL;
    struct kova_task *before = NULL, *t = kova_page.first;
    for (int ahead = 0; t != NULL && t->group != g; ahead++) {
        if (waits && ahead == KOVA_PAGE_AHEAD) return NULL;
        before = t;
        t = t->queued;
    }
    if (t == NULL || (waits && kova_page_turn_over())) return NULL;
    if (before != NULL) before->queued = t->queued;
    else kova_page.first = t->queued;
    if (kova_page.last == t) kova_page.last = before;
    t->queued = NULL;
    t->cpu_ready.turn = depth;
    return t;
}

KOVA_SYS void kova_io_end(struct kova_group *g) {
    (void)g;
}

static void kova_page_wait(struct kova_page_wait *w, const char *at) {
    struct kova_page_stack *s = kova_page_now;
    if (s == NULL) kova_panic("this call has to wait, and it came from the page, which can't wait", at);
    kova_page_others = kova_page_let_others;
    w->stack = s;
    w->due = UINT64_MAX;
    kova_page_time(w);
    // A deadlock's panic names `main`'s line, and knows by `next` that it waits.
    const char *caller = kova_caller;
    kova_caller = s->locals.caller = at;
    if (s == &kova_page_main) s->next = s;
    struct kova_page_stack *next = kova_page_next(NULL);
    if (next != s) kova_page_switch(s, next);
    kova_caller = caller;
}

KOVA_SYS void kova_io_switch(void) {
    void (*const others)(void) = kova_page_others;
    if (others != NULL) others();
}

#ifdef __EMSCRIPTEN__
static void kova_page_wait_frame(const char *at) {
    struct kova_page_wait w = {.waiter = {.owner = &kova_page.wake, .active = true}, .until = UINT64_MAX, .after = kova_page_frame};
    if (kova_page_frame == NULL) kova_js_frame();
    kova_page_frame = &w;
    kova_page_wait(&w, at);
}
#endif

static bool kova_page_park(struct kova_waiter *me, const struct kova_stop *stop, const char *at) {
    (void)stop;
    kova_page_wait((void *)me, at);
    return true;
}

KOVA_SYS void kova_io_park_notified(struct kova_word_lock *lock, struct kova_waiter **subscription, const struct kova_stop *stop, const char *at) {
    struct kova_page_wait w = {.waiter = {.owner = &kova_page.wake, .active = true}, .until = UINT64_MAX};
    kova_park_source(lock, subscription, &w.waiter, stop, kova_page_park, at);
}

KOVA_SYS void kova_io_park_until(const struct kova_stop *stop, uint64_t until, const char *at) {
    struct kova_page_wait w = {.waiter = {.owner = &kova_page.wake, .active = true}, .until = until};
    if (kova_wait_begin(&w.waiter, stop) == 0) kova_page_wait(&w, at);
    else kova_wait_retire(&w.waiter);
}

KOVA_SYS bool kova_wake_is_local(const struct kova_wait_wake *wake) {
    (void)wake;
    return kova_page.running;
}

// From outside a chain, as in a call by the page.
KOVA_SYS void kova_sys_wakeup_post(const struct kova_sys_wakeup *w) {
    kova_wake_check();
    (void)w;
    kova_page_ask();
}

KOVA_SYS bool kova_io_defer_cpu_start(struct kova_task *t) {
    (void)t;
    return false;
}

#ifdef KOVA_SYS_JS_START
// ── Calls that the page waits for ───────────────────────────────────────────────────────────
// Each is a task, so that it can wait and hold a lock, of a group that nothing ever ends.
struct kova_page_call {
    struct kova_task task;
    void (*run)(void *);
    void *call;
};

KOVA_STATE struct kova_group kova_page_calls;
KOVA_STATE struct kova_task *kova_page_call, *kova_page_call_last; // To start.

// To JavaScript: whether a task runs, and has called it.
KOVA_PAGE_EXPORT(kova_page_inside) bool kova_page_inside(void) {
    return kova_page_now != NULL;
}

// To JavaScript, once it has made calls: gives what runs now, or NULL. Where the tasks gave the page this turn, they
// go on after it.
KOVA_PAGE_EXPORT(kova_page_called) struct kova_page_stack *kova_page_called(void) {
    return kova_page.asked ? NULL : kova_page_turn(KOVA_PAGE_ASKED);
}

static void kova_page_call_start(void *self, void *job) {
    (void)self;
    struct kova_task *t = job;
    if (kova_page_call != NULL) kova_page_call_last->queued = t;
    else kova_page_call = t;
    kova_page_call_last = t;
}

// `own`: the running stack is free for it.
static void kova_page_call_admit(bool own) {
    struct kova_task *t = kova_page_call;
    if (t == NULL || kova_page.stacks - kova_page.idles >= (size_t)KOVA_PAGE_CALLS + own) return;
    kova_page_call = t->queued;
    kova_io_enqueue(t, t->at);
}

static void kova_page_call_run(struct kova_task *t) {
    const struct kova_page_call *c = (void *)t;
    c->run(c->call);
    kova_js_ended(c->call);
}

// It starts once JavaScript calls `kova_page_called`.
static void kova_sys_js_start(void (*run)(void *), void *call, const char *at) {
    KOVA_REACHES(kova_page_inside);
    KOVA_REACHES(kova_page_called);
    KOVA_REACHES(kova_page_overflow);
    KOVA_REACHES(kova_page_task);
    KOVA_REACHES(kova_page_turn);
    struct kova_group *g = &kova_page_calls;
    if (g->start == NULL) {
        kova_group_open(g, NULL, kova_page_call_start, NULL, true);
        kova_io_open(g, true, at);
        kova_page_calls_next = kova_page_call_admit;
    }
    struct kova_page_call *c = kova_alloc(sizeof *c, at);
    c->run = run;
    c->call = call;
    kova_spawn(g, &c->task, kova_page_call_run, NULL, NULL, false, at);
}
#endif

#ifdef KOVA_SYS_JS_CALL
// ── What JavaScript gives later ─────────────────────────────────────────────────────────────
// Where a task waits for a promise or a stream, in its own frame: JavaScript has the address as long as it waits.
struct kova_page_place {
    struct kova_word_lock lock;
    struct kova_waiter *parked;
};
_Static_assert(sizeof(struct kova_page_place) <= 16, "`std::Js.settled` has sixteen bytes for it");

// From JavaScript, in a turn of the page or between two tasks, never in a call by the program: something came.
// Continue the chain within its old time budget. Starting a fresh turn here would starve the page when a loop
// waits for promises that are already resolved. Asking the page for a turn on every answer costs a message each.
KOVA_PAGE_EXPORT(kova_page_came) struct kova_page_stack *kova_page_came(struct kova_page_place *place) {
    if (place->parked == NULL) return NULL;
    const bool start = !kova_page.running && !kova_page.asked;
    if (start) kova_page.running = true;
    kova_notify(place->parked);
    return start ? kova_page_next(NULL) : NULL;
}

// `Listen.only`, before an event is queued. The event may have fired inside a call by a task, whose stack then has
// frames of JavaScript that can't be suspended. So nothing in here is on a task's stack: a lock gives no other task a
// turn, and one that would have to wait panics.
static uint32_t (*kova_page_test)(uint32_t test, uint32_t event);
KOVA_PAGE_EXPORT(kova_page_filter) uint32_t kova_page_filter(uint32_t test, uint32_t event) {
    struct kova_page_stack *const s = kova_page_now;
    kova_page_now = NULL;
    const uint32_t wanted = kova_page_test(test, event);
    kova_page_now = s;
    return wanted;
}

// The running task's number, 0 for `main`: who reads the queue of events, and who sends to it.
KOVA_PAGE_EXPORT(kova_page_running) uint32_t kova_page_running(void) {
    return (uint32_t)kova_task_id(kova_task_now);
}

static void kova_sys_js_filter(uint32_t (*run)(uint32_t test, uint32_t event)) {
#ifdef __EMSCRIPTEN__
    extern void kova_js_filter(uint32_t (*filter)(uint32_t, uint32_t), uint32_t (*running)(void));
    kova_js_filter(kova_page_filter, kova_page_running);
#else
    KOVA_REACHES(kova_page_filter);
    KOVA_REACHES(kova_page_running);
#endif
    kova_page_test = run;
}

static void kova_sys_js_wait(void *at_place, const struct kova_stop *stop, const char *at) {
#ifdef __EMSCRIPTEN__
    // As for task and turn, pass its table index rather than keep an export in every program.
    extern void kova_js_listen(struct kova_page_stack *(*came)(struct kova_page_place *));
    kova_js_listen(kova_page_came);
#else
    KOVA_REACHES(kova_page_came);
#endif
    struct kova_page_place *place = at_place;
    kova_page.outside++;
    kova_word_lock_take(&place->lock);
    kova_io_park_notified(&place->lock, &place->parked, stop, at);
    kova_word_lock_drop(&place->lock);
    kova_page.outside--;
    // A long deadline must not keep an otherwise idle library alive after the answer.
    if (kova_page.alarm && !kova_page.timers) {
        kova_page.alarm = 0;
        kova_js_timer(0);
    }
}
#endif

// There is no other thread.
KOVA_SYS bool kova_io_c_call(void (*run)(void *), void *args, const char *at) {
    (void)run;
    (void)args;
    (void)at;
    return false;
}

#ifdef KOVA_TRACE
// No note of a task that holds the thread: a page has only the time of day, by which each task of a busy machine would.
// The browser's own tools show long tasks.
KOVA_SYS void kova_io_task_site(const struct kova_io_site *site) {
    (void)site;
}

KOVA_SYS void kova_io_hold_word_wait(void) {
}
#endif
