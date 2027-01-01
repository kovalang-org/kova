// Stack traces for development-mode panics. Each development image carries a PC table, a
// row per traced function that the compiler writes beside its code: the code's bounds, the
// name the trace prints (none for a function of `std`), for each call it makes, the line it
// is at, and under the checking heap, for each raw-pointer read or write, its line. A trace
// walks the frame-pointer chain (every Kova function and all of the runtime's C keep the
// frame pointer, `rbp` or `x29`), checks each frame against the stack's bounds, and looks
// each return address up in the table; where C keeps no such chain the system finds the callers
// (`KOVA_SYS_UNWINDS`). Native code stores nothing per call.
// Walking needs no debug information and allocates nothing, so the stack-overflow handler can
// trace from the alternate stack too.

// A row (`mir/pc_table.kova`). Each `int32_t` is an address relative to its own field,
// or 0 for none: the code's start and the row's details, which a stop row has none of.
struct kova_pc_func {
    int32_t code;
    uint32_t size;
    int32_t info;
    uint32_t flags;
};
// The walk ends at a frame that returns into a stop row's code: an entry the runtime or a
// launcher calls, for a test, `main` or a task.
#define KOVA_PC_STOP 1u
// The row's details list its raw-pointer reads and writes after its calls (`kova_pc_list`).
#define KOVA_PC_ACCESSES 2u
struct kova_pc_call {
    uint32_t ret; // offset in the code of the call's return, or of an access's start
    int32_t at;
};
// A row's calls or accesses, each in their code's order.
struct kova_pc_list {
    uint32_t count;
    struct kova_pc_call calls[];
};
struct kova_pc_info {
    int32_t name;
    uint32_t count;
    struct kova_pc_call calls[];
    // With KOVA_PC_ACCESSES, then a `struct kova_pc_list` of the accesses.
};

static const void *kova_pc_field(const int32_t *field) {
    return *field == 0 ? NULL : (const char *)field + *field;
}

// The rows of this image, one after another in their code's order: those the hosted loader
// laid out (`kova_pc_register`), or those a linker bounds with these symbols, the system
// linker's for the section `kova_pc` or `link/elf.kova`'s, where the OS's object format has them
// (`os/sys.h`).
#ifdef KOVA_SYS_PC_START
extern const struct kova_pc_func KOVA_SYS_PC_START[] KOVA_SYS_PC_LABEL(start) __attribute__((weak, visibility("hidden")));
extern const struct kova_pc_func KOVA_SYS_PC_STOP[] KOVA_SYS_PC_LABEL(end) __attribute__((weak, visibility("hidden")));
#endif
KOVA_STATE const struct kova_pc_func *kova_pc_rows;
KOVA_STATE size_t kova_pc_count;

KOVA_RT void kova_pc_register(const unsigned char *start, size_t size) {
    kova_pc_rows = (const void *)start;
    kova_pc_count = size / sizeof *kova_pc_rows;
}

struct kova_pc {
    const struct kova_pc_func *rows;
    size_t count;
    bool sorted; // else a lookup scans every row
};

static struct kova_pc kova_pc_table(void) {
    struct kova_pc t = {kova_pc_rows, kova_pc_count, true};
#ifdef KOVA_SYS_PC_START
    const struct kova_pc_func *start = KOVA_SYS_PC_START, *stop = KOVA_SYS_PC_STOP;
    if (t.rows == NULL && start != NULL && stop > start) {
        t.rows = start;
        t.count = (size_t)(stop - start);
    }
#endif
    // Every writer lays the rows out in their code's order; a linker might not.
    for (size_t i = 1; i < t.count && t.sorted; i++)
        t.sorted = (uintptr_t)kova_pc_field(&t.rows[i - 1].code) < (uintptr_t)kova_pc_field(&t.rows[i].code);
    return t;
}

// The row whose code holds `pc`.
static const struct kova_pc_func *kova_pc_row(const struct kova_pc *t, uintptr_t pc) {
    if (!t->sorted) {
        for (size_t i = 0; i < t->count; i++)
            if (pc - (uintptr_t)kova_pc_field(&t->rows[i].code) < t->rows[i].size) return &t->rows[i];
        return NULL;
    }
    size_t lo = 0, hi = t->count;
    while (lo < hi) {
        const size_t mid = lo + (hi - lo) / 2;
        if ((uintptr_t)kova_pc_field(&t->rows[mid].code) <= pc) lo = mid + 1;
        else hi = mid;
    }
    if (lo == 0) return NULL;
    const struct kova_pc_func *f = &t->rows[lo - 1];
    return pc - (uintptr_t)kova_pc_field(&f->code) < f->size ? f : NULL;
}

// The call of `f`'s whose return is at offset `ret` of its code.
static const struct kova_pc_call *kova_pc_call(const struct kova_pc_func *f, uint32_t ret) {
    const struct kova_pc_info *info = kova_pc_field(&f->info);
    if (info == NULL) return NULL;
    size_t lo = 0, hi = info->count;
    while (lo < hi) {
        const size_t mid = lo + (hi - lo) / 2;
        if (info->calls[mid].ret < ret) lo = mid + 1;
        else hi = mid;
    }
    return lo < info->count && info->calls[lo].ret == ret ? &info->calls[lo] : NULL;
}

// An iterative cleanup can suspend several hidden std calls without making native calls for
// them. A run is one record with the same printed count. Records live in `kova_top`, which only
// the runtime reads and writes; native code calls `kova_trace_enter_run` and `kova_trace_leave`
// around such a cleanup.
struct kova_trace_run {
    struct kova_frame frame;
    size_t count;
};
static const char kova_trace_run_marker;

static const char *kova_trace_name(const struct kova_frame *f) {
    return f->fn == &kova_trace_run_marker ? NULL : f->fn;
}

// The top of the stack `lo` is on: a fiber's, or this thread's (`kova_stack_hi`); on a thread
// the runtime didn't start, as far as a stack reaches.
static uintptr_t kova_trace_hi(uintptr_t lo, bool overflow) {
    const uintptr_t reach = kova_native_reach() != 0 ? kova_native_reach() : (uintptr_t)9 << 20;
#ifdef KOVA_TASKS_SUSPEND
    const struct kova_fiber_guard *guard = kova_io_guard;
    if (guard != NULL) {
        const uintptr_t top = guard->lo + guard->size + KOVA_STACK_SIZE;
        if (overflow || lo - guard->lo < top - guard->lo) return top;
    }
#endif
    // Bound an overflow's probe and walk by the same top, even if the interrupted stack
    // pointer is past it. Without exact bounds, stop at a known frame.
    if (overflow) return kova_stack_hi != 0 ? kova_stack_hi : kova_stack_top;
    if (kova_stack_hi != 0 && lo < kova_stack_hi && kova_stack_hi - lo <= reach) return kova_stack_hi;
    return lo + reach;
}

// A line of the trace: a function's frame, `count` of them in a row the same, at the same
// line; or, with `fn` NULL, `count` frames of `std` in a row.
struct kova_trace_line {
    const char *fn;
    const char *at;
    size_t count;
};

// Whether two names or lines are the same: C may write one string literal twice.
static bool kova_trace_same(const char *a, const char *b) {
    return a == b || (a != NULL && b != NULL && strcmp(a, b) == 0);
}

// The frames of this thread, innermost first: those the walk finds in the table, merged by
// stack address with the runtime's records.
struct kova_cursor {
    struct kova_pc pc;
    const struct kova_frame *rec;
#ifdef KOVA_SYS_UNWINDS
    struct kova_sys_walk walk;
#else
    uintptr_t fp, lo, hi;
#endif
    // The next frame found, its function's row, line and frame address.
    bool found;
    const struct kova_pc_func *f;
    const char *at;
    uintptr_t owner;
    // A frame an inlined body's panic names first (`kova_inline_panic`).
    const char *inlined;
};

// The next frame outwards: the address its call returns to, or 0 after the last, and its frame's.
static inline uintptr_t kova_cursor_step(struct kova_cursor *c, uintptr_t *owner) {
#ifdef KOVA_SYS_UNWINDS
    return kova_sys_walk_next(&c->walk, owner);
#else
    const uintptr_t fp = c->fp;
    if (fp == 0) return 0;
    // The frames past a helper's work are the helper's own: the walk goes on at the jump.
    const bool jumped = c->rec != NULL && c->rec->fn == &kova_trace_jump_marker && fp > (uintptr_t)c->rec;
    if (jumped || (fp & 7) != 0 || fp < c->lo || c->hi < 16 || fp > c->hi - 16) return c->fp = 0;
    const uintptr_t next = ((const uintptr_t *)fp)[0];
    c->fp = next > fp ? next : 0;
    c->lo = fp + 16;
    *owner = next > fp ? next : UINTPTR_MAX;
    return ((const uintptr_t *)fp)[1];
#endif
}

// Finds the next frame of the table, unless one is found.
static void kova_cursor_find(struct kova_cursor *c) {
    uintptr_t ret, owner = 0;
    while (!c->found && (ret = kova_cursor_step(c, &owner)) != 0) {
        const struct kova_pc_func *f = kova_pc_row(&c->pc, ret);
        if (f == NULL) continue;
        const struct kova_pc_call *call = kova_pc_call(f, (uint32_t)(ret - (uintptr_t)kova_pc_field(&f->code)));
        if (call == NULL && !(f->flags & KOVA_PC_STOP)) continue;
        c->found = true;
        c->f = f;
        c->at = call != NULL ? kova_pc_field(&call->at) : NULL;
        c->owner = owner;
    }
}

// Whether the next item is a record, which lives in its frame below the found frame's.
static const struct kova_frame *kova_cursor_record(struct kova_cursor *c) {
    for (;;) {
        kova_cursor_find(c);
        const struct kova_frame *r = c->rec;
        if (r == NULL || (c->found && (uintptr_t)r >= c->owner)) return NULL;
        if (r->fn != &kova_trace_jump_marker) return r;
#ifdef KOVA_SYS_UNWINDS
        return NULL; // no thread hands its work to a helper there
#else
        // A helper thread's work: the walk goes on where the stack that handed it over was.
        const struct kova_trace_jump *j = (const void *)r;
        *c = (struct kova_cursor){.pc = c->pc, .rec = r->up, .fp = j->fp, .lo = j->lo, .hi = j->hi};
#endif
    }
}

// The next item, without moving past it: a frame, or `count` hidden frames of `std` (`fn` NULL).
static bool kova_cursor_peek(struct kova_cursor *c, struct kova_trace_line *out) {
    if (c->inlined != NULL) {
        *out = (struct kova_trace_line){c->inlined, NULL, 1};
        return true;
    }
    const struct kova_frame *r = kova_cursor_record(c);
    if (r != NULL) {
        *out = (struct kova_trace_line){kova_trace_name(r), r->at,
                                        r->fn == &kova_trace_run_marker ? (size_t)((const struct kova_trace_run *)(const void *)r)->count : 1};
        return true;
    }
    if (!c->found || (c->f->flags & KOVA_PC_STOP)) return false;
    const struct kova_pc_info *info = kova_pc_field(&c->f->info);
    *out = (struct kova_trace_line){kova_pc_field(&info->name), c->at, 1};
    return true;
}

static void kova_cursor_pop(struct kova_cursor *c) {
    if (c->inlined != NULL) {
        c->inlined = NULL;
        return;
    }
    const struct kova_frame *r = kova_cursor_record(c);
    if (r != NULL) c->rec = r->up;
    else c->found = false;
}

#ifndef KOVA_SYS_UNWINDS
// Whether the frame record at `fp` returns into a call the table names.
static bool kova_trace_returns(const struct kova_pc *t, uintptr_t fp, uintptr_t lo, uintptr_t hi) {
    if ((fp & 7) != 0 || fp < lo || hi < 16 || fp > hi - 16) return false;
    const uintptr_t ret = ((const uintptr_t *)fp)[1];
    const struct kova_pc_func *f = kova_pc_row(t, ret);
    return f != NULL && kova_pc_call(f, (uint32_t)(ret - (uintptr_t)kova_pc_field(&f->code))) != NULL;
}

// The innermost frame record at or above `lo`: one that returns into a call of the table, and
// whose caller's record does too, or 0.
static uintptr_t kova_trace_record(const struct kova_pc *t, uintptr_t lo, uintptr_t hi) {
    for (uintptr_t fp = (lo + 7) & ~(uintptr_t)7; hi >= 16 && fp <= hi - 16; fp += 8) {
        if (!kova_trace_returns(t, fp, lo, hi)) continue;
        const uintptr_t next = ((const uintptr_t *)fp)[0];
        if (next > fp && kova_trace_returns(t, next, fp + 16, hi)) return fp;
    }
    return 0;
}
#endif

// Starts at the caller of the runtime function that asks, or where an overflow faulted.
__attribute__((noinline)) static struct kova_cursor kova_cursor_start(void) {
    struct kova_cursor c = {.pc = kova_pc_table(), .rec = kova_top};
    const struct kova_sys_fault *fault = kova_fault_record.regs;
#ifdef KOVA_SYS_UNWINDS
    kova_sys_walk_start(&c.walk, fault);
    if (fault == NULL) return c;
    // The tables say how to leave a function wherever it is, so the walk has the caller of one that has no frame yet:
    // left to add is the call that faulted as it pushed its return. No address is above this floor.
    const uintptr_t floor = UINTPTR_MAX, hi = 0;
#else
    const uintptr_t floor = kova_fault_record.floor;
    if (fault == NULL) {
        // From the caller's frame, which outlives this one.
        c.fp = *(const uintptr_t *)__builtin_frame_address(0);
        c.lo = c.fp;
        c.hi = kova_trace_hi(c.lo, false);
        return c;
    }
    c.fp = fault->fp;
    c.lo = fault->sp > floor ? fault->sp : floor;
    c.hi = kova_trace_hi(c.lo, floor != 0);
    if (c.lo >= c.hi) return (struct kova_cursor){0};
    // C that uses the frame pointer for data, as a sanitizer's allocator does, leaves no frame
    // there: the walk starts at the innermost frame record on the stack instead.
    if ((c.fp & 7) != 0 || c.fp < c.lo || c.fp >= c.hi) c.fp = kova_trace_record(&c.pc, c.lo, c.hi);
    const uintptr_t hi = c.hi;
#endif
    // The faulting function: before its frame is made, or as it makes a call, the return
    // address its processor's instructions show names its line (`arch/*/fault.h`), which
    // the instruction it faulted at tells, as the walk can't: its frame record isn't stored
    // yet, or is the caller's. A Kova function that faulted elsewhere has made no call yet
    // and is left out.
    const unsigned char *ip = (const unsigned char *)fault->ip;
    const struct kova_pc_func *f = kova_pc_row(&c.pc, fault->ip);
    uintptr_t ret = 0;
    KOVA_FAULT_RETURN(ret, ip, f, fault, c.fp, floor, hi);
    const struct kova_pc_func *g = ret != 0 ? kova_pc_row(&c.pc, ret) : NULL;
    const struct kova_pc_call *call = g != NULL ? kova_pc_call(g, (uint32_t)(ret - (uintptr_t)kova_pc_field(&g->code))) : NULL;
    if (call != NULL) {
        c.found = true;
        c.f = g;
        c.at = kova_pc_field(&call->at);
        c.owner = fault->fp;
    }
    return c;
}

// The line of the trace that starts at the cursor, which moves past it.
static struct kova_trace_line kova_trace_next(struct kova_cursor *c) {
    struct kova_trace_line l, it;
    (void)kova_cursor_peek(c, &l);
    l.count = 0;
    while (kova_cursor_peek(c, &it) && kova_trace_same(it.fn, l.fn) && (l.fn == NULL || kova_trace_same(it.at, l.at))) {
        l.count += it.count;
        kova_cursor_pop(c);
    }
    return l;
}

// A trace longer than this shows its innermost and outermost lines only, this many of
// each half (provisional).
#define KOVA_TRACE_LINES 20

// No printf: the stack overflow handler also writes these lines. Keep even a
// pipe-atomic line's padding in one write, without using the alternate stack: Linux's
// pipes take 4 KiB whole, macOS's 512 bytes.
#define KOVA_TRACE_SPACES 4096
static const char kova_trace_spaces[KOVA_TRACE_SPACES] = {[0 ... KOVA_TRACE_SPACES - 1] = ' '};

static void kova_trace_frame(struct kova_diag *d, size_t width, const char *fn, const char *at, size_t count) {
    size_t pad = width - strlen(fn);
    struct kova_sys_part start[] = {kova_diag_text("  in "), kova_diag_text(fn)};
    char digits[KOVA_DIAG_DIGITS];
    const struct kova_sys_part number = count > 1 ? kova_diag_uint(digits, count) : kova_diag_bytes(NULL, 0);
    if (pad > sizeof kova_trace_spaces) {
        kova_diag_record(d, start, sizeof start / sizeof *start);
        start[0].n = start[1].n = 0;
        do {
            kova_diag_write(d, kova_trace_spaces, sizeof kova_trace_spaces);
            pad -= sizeof kova_trace_spaces;
        } while (pad > sizeof kova_trace_spaces && !d->failed);
        if (d->failed) return;
    }
    KOVA_DIAG_RECORD(d, start[0], start[1], kova_diag_bytes(kova_trace_spaces, pad),
                     kova_diag_text(" "), kova_diag_text(at),
                     kova_diag_text(count > 1 ? " × " : ""), number, kova_diag_text("\n"));
}

// The body an inlined call's panic is in, which has no frame of its own (`kova_inline_panic`).
KOVA_LOCAL(const char *, kova_trace_inlined)
#define kova_trace_inlined (*kova_trace_inlined_here())

// Whether the panic is a stack overflow (`kova_trace_overflow`).
KOVA_LOCAL(bool, kova_trace_overflowing)
#define kova_trace_overflowing (*kova_trace_overflowing_here())

// Leaves out a stack overflow's frames that have made no call yet: a fault in one, or
// ThreadSanitizer's depth count as one enters.
static void kova_cursor_skip_uncalled(struct kova_cursor *c) {
    struct kova_trace_line it;
    if (!kova_trace_overflowing) return;
    while (kova_cursor_peek(c, &it) && it.at == NULL) kova_cursor_pop(c);
}

// Prints the trace of this thread's frames, after the panic's line, which names `at`. The
// frames of `std` the panic is in are left out: its line is that of the call from outside
// `std`, which the frame below them names. A function's frame names the panic's line.
static void kova_trace(struct kova_diag *d, const char *at) {
    if (d->failed) return;
    struct kova_cursor start = kova_cursor_start();
    start.inlined = kova_trace_inlined;
    kova_cursor_skip_uncalled(&start);
    struct kova_trace_line it;
    bool in_std = false;
    while (kova_cursor_peek(&start, &it) && it.fn == NULL) {
        kova_cursor_pop(&start);
        in_std = true;
    }
    if (!kova_cursor_peek(&start, &it)) return;
    size_t lines = 0;
    for (struct kova_cursor f = start; kova_cursor_peek(&f, &it); lines++) (void)kova_trace_next(&f);
    // Which lines are shown, and the width of their names.
    const size_t half = KOVA_TRACE_LINES / 2;
    const bool cut = lines > KOVA_TRACE_LINES;
    size_t width = 0;
    size_t i = 0;
    for (struct kova_cursor f = start; kova_cursor_peek(&f, &it); i++) {
        const struct kova_trace_line l = kova_trace_next(&f);
        if (cut && i >= half && i < lines - half) continue;
        const size_t len = l.fn != NULL ? strlen(l.fn) : 0;
        if (len > width) width = len;
    }
    i = 0;
    size_t hidden = 0;
    for (struct kova_cursor f = start; kova_cursor_peek(&f, &it) && !d->failed; i++) {
        struct kova_trace_line l = kova_trace_next(&f);
        if (cut && i >= half && i < lines - half) {
            hidden += l.count;
            if (i == lines - half - 1) {
                char digits[KOVA_DIAG_DIGITS];
                KOVA_DIAG_RECORD(d, kova_diag_text("  … "), kova_diag_uint(digits, hidden),
                                 kova_diag_text(" frames\n"));
            }
            continue;
        }
        if (l.fn == NULL) {
            char digits[KOVA_DIAG_DIGITS];
            KOVA_DIAG_RECORD(d, kova_diag_text("  … "), kova_diag_uint(digits, l.count),
                             kova_diag_text(l.count == 1 ? " frame in std\n" : " frames in std\n"));
            continue;
        }
        // The innermost frame is where the panic is, unless that is in `std`.
        const char *line = l.at != NULL ? l.at : "(no call yet)";
        if (i == 0 && !in_std && !kova_trace_same(at, l.at)) {
            line = at;
            // Its frames from the second on are at a call, another line.
            if (l.count > 1) {
                kova_trace_frame(d, width, l.fn, line, 1);
                l.count--;
                line = l.at != NULL ? l.at : "(no call yet)";
            }
        }
        kova_trace_frame(d, width, l.fn, line, l.count);
    }
}

// The line of the latest call or raw-pointer access of `calls` that starts at or before
// `off`, and that offset, or NULL; an access starts where a call before it returns.
static const char *kova_trace_latest(const struct kova_pc_call *calls, uint32_t count, uint32_t off, uint32_t *start) {
    const char *at = NULL;
    for (uint32_t k = 0; k < count && calls[k].ret <= off; k++) {
        *start = calls[k].ret;
        at = kova_pc_field(&calls[k].at);
    }
    return at;
}

// The line the innermost frame is at (the checking heap's reports): where a fault interrupted
// a Kova function, the line of the raw-pointer read or write, or else the call, latest before
// it; else, as where it interrupted C, that of the innermost call of a Kova function that has
// one: a copy or a C string's read before a body's first located call has none.
static const char *kova_trace_line_now(void) {
    const struct kova_sys_fault *fault = kova_fault_record.regs;
    if (fault != NULL) {
        const struct kova_pc t = kova_pc_table();
        const struct kova_pc_func *f = kova_pc_row(&t, fault->ip);
        const struct kova_pc_info *info = f != NULL ? kova_pc_field(&f->info) : NULL;
        if (info != NULL) {
            const uint32_t off = (uint32_t)(fault->ip - (uintptr_t)kova_pc_field(&f->code));
            const struct kova_pc_list *accesses = (f->flags & KOVA_PC_ACCESSES) ? (const struct kova_pc_list *)(info->calls + info->count) : NULL;
            uint32_t call = 0, access = 0;
            const char *called = kova_trace_latest(info->calls, info->count, off, &call);
            const char *accessed = accesses != NULL ? kova_trace_latest(accesses->calls, accesses->count, off, &access) : NULL;
            if (accessed != NULL && access >= call) return accessed;
            if (called != NULL) return called;
        }
    }
    struct kova_cursor c = kova_cursor_start();
    struct kova_trace_line it;
    while (kova_cursor_peek(&c, &it)) {
        if (it.at != NULL) return it.at;
        kova_cursor_pop(&c);
    }
    return NULL;
}

// A stack overflow's panic (`kova_on_fault`): at the innermost call, as the frames that have
// made none yet are left out, so the trace ends at that call.
__attribute__((noreturn)) static void kova_trace_overflow(void) {
    kova_trace_overflowing = true;
    struct kova_cursor c = kova_cursor_start();
    kova_cursor_skip_uncalled(&c);
    struct kova_trace_line it;
    kova_panic("stack overflow", kova_cursor_peek(&c, &it) && it.at != NULL ? it.at : "an unknown line");
}

// An inlined call-free body has no frame until it panics: the trace names it first, and the
// call it was inlined at names the suspended caller's line (`mir/emit.kova`).
KOVA_RT_COLD kova_inline_panic(const char *reason, const char *at, const char *name, const char *caller) {
    (void)caller;
    kova_trace_inlined = name;
    kova_panic(reason, at);
}

KOVA_RT void kova_trace_enter_run(struct kova_trace_run *run, size_t count) {
    run->frame = (struct kova_frame){kova_top, &kova_trace_run_marker, NULL};
    run->count = count;
    if (count != 0) kova_top = &run->frame;
}

KOVA_RT void kova_trace_leave(struct kova_frame *f) {
    kova_top = f->up;
}
