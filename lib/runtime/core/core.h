// Core runtime operations that can fail take the source location to report when they panic.

#include <float.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

// Clang warns about an unused static function even when it is inline.
#define KOVA_FN static inline __attribute__((unused))

// State private to the runtime object.
#define KOVA_STATE __attribute__((unused)) static

// A check's failure calls a `cold` function that doesn't return, which is enough for the C
// compiler to lay out the path that passes as the straight one: `__builtin_expect` on each
// check costs ~2% of the build at gcc -O2 and changes no layout, only a few instructions. Each
// failure that formats its message does so in a cold function of its own, out of line, so a
// function that checks stays small enough to inline.
#define KOVA_COLD __attribute__((noreturn, cold, noinline, unused)) static void

// What `KOVA_RT` and `KOVA_EXPORT` (`os/sys.h`) don't mark is private to the runtime object:
// `KOVA_FN`, `KOVA_STATE`, `KOVA_COLD`, `static`. `KOVA_RT_COLD` is `KOVA_COLD` for an entry.
#define KOVA_RT_COLD __attribute__((noreturn, cold, noinline, unused)) KOVA_RT void

// Publish under the lock, wake after the outermost unlock. In particular, dropping
// an inbox lock inside a channel or stop notification is too early. One thread
// owns the list throughout: no task can switch stacks or park inside these locks.
struct kova_due {
    void (*send)(void *);
    void *arg;
};

struct kova_pending_wakes {
    struct kova_due first[4], *more;
    size_t count, capacity;
};

// A task can suspend in a callee. Never carry a pointer into this state across
// such a call: look it up again on the thread that resumes the stack. The
// native waiter, panic records and the ABI's caller slot have their own storage.
struct kova_thread_state {
#ifdef KOVA_CPU_FIBERS
    struct kova_cpu_stack *cpu_on;
#endif
    void *task;
    uint64_t root_id;
    struct kova_rw_hold *rw_holds;
    struct kova_world *sim_now, *sim_held;
#ifndef KOVA_LIBRARY
    struct kova_cpu_slots *cpu_slot, *foreign_cpu;
#endif
#ifdef KOVA_TASKS_SUSPEND
#ifndef KOVA_SYS_THREAD_NEVER_SLEEPS
    struct kova_group *io_group;
    struct kova_io_fiber *io_current;
    struct kova_io_worker *io_owner;
#endif
    const struct kova_fiber_guard *volatile io_guard;
    const struct kova_io_c_work *io_c_current;
#endif
#ifdef KOVA_TRACE
    struct kova_frame *top;
#endif
#if __has_feature(thread_sanitizer)
    unsigned call_depth;
#endif
    unsigned locks_held;
#ifndef KOVA_SYS_THREAD_NEVER_SLEEPS
    struct kova_pending_wakes wakes;
#endif
};
KOVA_LOCAL(struct kova_thread_state, kova_state)
#define kova_locks_held (kova_state_here()->locks_held)
#ifndef KOVA_SYS_THREAD_NEVER_SLEEPS
#define kova_wakes (kova_state_here()->wakes)
#endif

// Whether a panic is under way. A task panics on a thread of its own, and the first to
// panic ends the process: another that panics meanwhile waits for that, so one panic is
// printed.
KOVA_STATE uint32_t kova_panicking;

// The panics this thread has begun, while it is the one that prints.
KOVA_LOCAL(uint8_t, kova_panics)
#define kova_panics (*kova_panics_here())

// Before a panic's first word: a thread that isn't the first sleeps here for the process's end.
// The first may panic again as it prints, as by a fault in the reason's bytes or in a signal
// handler of the program's C: that panic is printed too, and a third ends the process at once,
// since nobody else would. The count comes before the exchange, so a handler that interrupts the
// two never sleeps on its own thread's panic.
KOVA_FN void kova_panic_begin(void) {
    if (kova_panics == 2) kova_sys_abort();
    if (kova_panics++ == 1 || !__atomic_exchange_n(&kova_panicking, 1, __ATOMIC_SEQ_CST)) return;
    kova_panics = 0;
    for (;;) kova_sys_address_wait(&kova_panicking, 1);
}

// The panic this thread prints, if any, at `kova_panic_at`, and its reason until its line is
// printed: one met near the end of the stack may overflow it as it prints, and `kova_on_fault`
// then prints the rest on the alternate stack, as `kova_panic` can't be entered twice.
KOVA_LOCAL(const char *, kova_panic_at)
#define kova_panic_at (*kova_panic_at_here())
KOVA_LOCAL(struct kova_sys_part, kova_panic_reason)
#define kova_panic_reason (*kova_panic_reason_here())
KOVA_LOCAL(struct kova_diag, kova_panic_diag)
#define kova_panic_diag (*kova_panic_diag_here())

// Where a test's panic writes its message (`test "…" panics "…"`), separate from standard
// error so ordinary output cannot pass the test. NULL when no panic is expected.
KOVA_EXPORT const char *kova_panic_path;

// Writes the message of a panic to `kova_panic_path`, if it is set, in place of what it held,
// as a signal handler may.
__attribute__((unused)) static void kova_panic_note(struct kova_sys_part reason) {
    if (kova_panic_path != NULL) kova_sys_note(kova_panic_path, reason);
}

// Development runtime variants define `KOVA_TRACE` and include `trace.h`.
#ifdef KOVA_TRACE
// Records only the runtime makes, which a trace merges by their stack addresses with the
// frames it walks (`trace.h`): a run of an iterative cleanup's hidden `std` calls, and where a
// helper thread's work goes on, on the stack that handed it over (`fn` a marker for both).
struct kova_frame {
    struct kova_frame *up;
    // The function's name, as the trace prints it; NULL for a function of `std`.
    const char *fn;
    const char *at;
};
struct kova_trace_jump {
    struct kova_frame frame;
    uintptr_t fp, lo, hi;
};
// One chain per native thread; the internal fiber slice saves it on suspension. Native code
// never reads it.
#define kova_top (kova_state_here()->top)
__attribute__((unused)) static void kova_trace(struct kova_diag *d, const char *at);
__attribute__((noreturn, unused)) static void kova_trace_overflow(void);
static uintptr_t kova_trace_hi(uintptr_t lo, bool overflow);
static const char kova_trace_jump_marker;
// Where the calling function's frame is, for a helper thread's trace to go on there.
#define KOVA_TRACE_HERE()                                                                        \
    ((struct kova_trace_jump){{kova_top, &kova_trace_jump_marker, NULL},                          \
                              (uintptr_t)__builtin_frame_address(0), (uintptr_t)__builtin_frame_address(0), \
                              kova_trace_hi((uintptr_t)__builtin_frame_address(0), false)})
// Where a fault interrupted the thread, for the trace to start (`kova_on_fault`): its registers,
// NULL while no fault is handled, and, for a stack overflow, the lowest address a trace may
// read (the stack's top if none), else 0. Where the fault came before the function made its frame, each
// processor's `arch/*/fault.h` finds the return address its caller's line is at (`trace.h`).
struct kova_fault {
    const struct kova_sys_fault *regs;
    uintptr_t floor;
};
KOVA_LOCAL(struct kova_fault, kova_fault)
#define kova_fault_record (*kova_fault_here())
// The top of this thread's stack, above every frame of it, with all below mapped down to its
// frames (`kova_sys_stack`), noted as it first runs the program's code or a lookup; 0 on
// a thread the runtime didn't start, or where the system won't say.
KOVA_LOCAL(uintptr_t, kova_stack_hi)
#define kova_stack_hi (*kova_stack_hi_here())

KOVA_FN void kova_stack_hi_set(void) {
    const struct kova_stack s = kova_sys_stack();
    kova_stack_hi = s.lo + s.size;
}
#endif

// A runtime invariant, not a user panic. Preserve the trap's SIGILL status.
KOVA_COLD kova_invariant_trap(void) {
    kova_tty_put_back();
    __builtin_trap();
}

// Runs before a panic's first line. Only the compiler sets it (`kova_compiler_stack`), to say that
// a panic of its own is a bug in it; NULL in every other program.
KOVA_STATE void (*kova_panic_first)(void);

// The three unsigned LEBs in a source place (`put_place` in link/wasm/encoding.kova).
static inline size_t kova_place_number(const uint8_t **p) {
    size_t n = 0;
    for (unsigned shift = 0;; shift += 7) {
        const uint8_t byte = *(*p)++;
        n |= (size_t)(byte & 127) << shift;
        if (byte < 128) return n;
    }
}

// Untraced code may pass a record. Split it into the file and `:line:column`, keeping both
// in the same write. Core prefixes paths starting with 0xff with ./ even for plain sites.
#define KOVA_POSITION_BYTES (2 * (1 + KOVA_DIAG_DIGITS))
KOVA_FN struct kova_sys_part kova_position(const char **at, char buf[KOVA_POSITION_BYTES]) {
    char *const end = buf + KOVA_POSITION_BYTES;
    if (*at == NULL || (uint8_t)**at != 0xff) return kova_diag_bytes(end, 0);
    const uint8_t *p = (const uint8_t *)*at + 1;
    *at -= kova_place_number(&p);
    const size_t row = kova_place_number(&p);
    const size_t col = kova_place_number(&p);
    char *s = kova_diag_digits(end, col);
    *--s = ':';
    s = kova_diag_digits(s, row);
    *--s = ':';
    return kova_diag_bytes(s, (size_t)(end - s));
}

KOVA_FN void kova_panic_line(struct kova_sys_part reason, const char *at) {
    if (kova_panic_first != NULL) kova_panic_first();
    struct kova_diag *d = &kova_panic_diag;
    if (d->failed) return;
    char buf[KOVA_POSITION_BYTES];
    const struct kova_sys_part position = kova_position(&at, buf);
    KOVA_DIAG_RECORD(d, kova_diag_text("panic: "), reason,
                     kova_diag_text(at != NULL ? " at " : ""),
                     kova_diag_text(at != NULL ? at : ""), position, kova_diag_text("\n"));
}

// Stops the program: a check that failed, or `panic("reason")`, the panic a writer asks for.
// A development build prints the stack trace after the panic's line.
KOVA_COLD kova_panic_parts(struct kova_sys_part reason, const char *at) {
    kova_panic_begin();
    kova_panic_reason = reason;
    kova_panic_at = at;
    kova_panic_note(reason);
    kova_tty_put_back();
    kova_panic_line(reason, at);
    kova_panic_reason.p = NULL;
#ifdef KOVA_TRACE
    kova_trace(&kova_panic_diag, at);
#endif
    kova_sys_abort();
}

KOVA_COLD kova_panic_here(const char *reason, const char *at) {
    kova_panic_parts(kova_diag_text(reason), at);
}

#ifdef __wasm__
KOVA_RT_COLD kova_integer_overflow(const char *at) { kova_panic_here("integer overflow", at); }
#endif

KOVA_RT_COLD kova_panic(const char *reason, const char *at) { kova_panic_here(reason, at); }
// The runtime's own calls go to the private one. Where generated code has a convention of its own
// (`KOVA_ABI`), a function of C's that calls an entry, even on a path that never runs, first saves
// ten vector registers, which that convention lets an entry overwrite and C's doesn't.
#define kova_panic(reason, at) kova_panic_here(reason, at)

// The line of the latest call through a function value, or before a drop that reaches `std`,
// which a function of `std` reached so panics at: the mistake is the caller's. A call by name
// passes its line instead. Each thread has its own slot.
KOVA_EXPORT _Thread_local const char *kova_caller = "(unknown)";
KOVA_LOCAL_ACCESS(kova_caller)
#define kova_caller (*kova_caller_here())

// The task the thread runs, its record; NULL outside every task, as in `main` or a test
// (see `kova_sim_here`).
#define kova_task_now (kova_state_here()->task)

struct kova_group;
struct kova_world;
struct kova_turn;

#ifdef KOVA_TASKS_SUSPEND
// The guard page below the running task's own stack, whose `KOVA_STACK_SIZE` bytes follow it: the
// transport sets it as it switches (`os/sys.h`). NULL on a thread's stack, and always where a
// task's stack has no guard page: `kova_sys_stack` then gives the running task's own.
struct kova_fiber_guard {
    uintptr_t lo;
    size_t size;
};
#define kova_io_guard (kova_state_here()->io_guard)
#endif

// A CPU runnable is either an unstarted task or a suspended stack waiting for a slot.
struct kova_cpu_ready {
    struct kova_cpu_ready *next, *prev;
    struct kova_task *task;
    // The number of the turn that started the task before the woken stacks; 0 for none.
    uint64_t turn;
};

struct kova_cpu_slots;
KOVA_FN struct kova_cpu_slots *kova_cpu_pause(void);
KOVA_FN void kova_cpu_resume(struct kova_cpu_slots *cpu);
KOVA_FN void kova_cpu_switch(void);

// A task: the record the compiler writes for a `spawn` line starts with this, and the
// arguments and the result follow it. The runtime of tasks, `group.h`, runs it; it is here
// because a simulated world (`sim.h`) starts its tasks too.
struct kova_task {
    // Calls the task's function with the arguments of the record, keeps its result there,
    // and sets `failed` when the result is an error.
    void (*run)(struct kova_task *);
    // Drops the result where its block's `}` didn't write it; NULL for a result that needs
    // no drop.
    void (*drop)(struct kova_task *);
    // Drops the owned arguments of a task that never started.
    void (*discard)(struct kova_task *);
    const char *at;
    struct kova_group *group;
    // The group's next task, in the order they were spawned.
    struct kova_task *next;
    // The next task in its group's pending queue, or of those of its group that wait for a CPU slot.
    struct kova_task *queued;
    struct kova_cpu_ready cpu_ready;
    // The simulated world whose turns it runs in, and its place in them; NULL on a real
    // `io` or `cpu`.
    struct kova_world *world;
    struct kova_turn *turn;
    // The process of the world it is a task of, `struct kova_sim_proc` (`sim.h`): the
    // spawner's, given as it starts; NULL for the world's own.
    void *proc;
    // Its number, which no other task has, given at its first use; 0 until then
    // (`kova_task_id`, `sim.h`). Relaxed: it publishes nothing, and a compare-exchange settles
    // a race to give it.
    uint64_t id;
#ifdef KOVA_TRACE
    struct kova_error_log *error_log;
#endif
    bool failed;
    // The block's `}` wrote the result, or the task never started.
    bool taken;
    // Its group keeps it, listed, until its block's `}` writes its result: its line has a
    // place. Any other is freed as it ends, but the first to fail (`kova_task_finish`).
    bool kept;
};

// `os::task_thread(job)`: defined by `group.h`, after the functions of the world that call it.
KOVA_RT void kova_os_task_thread(void *job, const char *at);

// Reject casts to a pointer of greater alignment even on targets permitting unaligned loads.
#ifdef __clang__
#pragma clang diagnostic error "-Wcast-align"
#else
#pragma GCC diagnostic error "-Wcast-align"
#pragma GCC diagnostic error "-Wcast-align=strict"
#endif
// The value of an `indirect` field is on the heap. Running out of memory is a panic.
__attribute__((malloc)) KOVA_RT void *kova_alloc(size_t size, const char *at) {
    // Even a zero-byte value needs a non-null pointer that can be freed.
    void *p = malloc(size == 0 ? 1 : size);
    if (p == NULL) kova_panic("out of memory", at);
    return p;
}

// Try to move the allocation at `p`, or start one for NULL, with room for `n`
// items. Overflow and allocation failure both leave `p` alone.
KOVA_FN __attribute__((always_inline)) void *kova_try_resize_items(void *p, size_t n, size_t size, const char *at) {
    (void)at; // The checking heap's realloc uses the site; libc's does not.
    if (size != 0 && n > SIZE_MAX / size) return NULL;
    const size_t bytes = n * size == 0 ? 1 : n * size;
    // A first allocation, as a list's first push: malloc takes a shorter path than realloc's.
    if (p == NULL) return malloc(bytes);
    return realloc(p, bytes);
}

KOVA_RT void *kova_resize(void *p, size_t n, size_t size, const char *at) {
    void *q = kova_try_resize_items(p, n, size, at);
    if (q == NULL) kova_panic("out of memory", at);
    return q;
}
#ifdef KOVA_ABI_APART
// The runtime's own calls go to a private one, as `kova_panic`'s do: adding a few bytes to a text took twice as long.
static void *kova_resize_here(void *p, size_t n, size_t size, const char *at) {
    void *q = kova_try_resize_items(p, n, size, at);
    if (q == NULL) kova_panic("out of memory", at);
    return q;
}
#define kova_resize(p, n, size, at) kova_resize_here(p, n, size, at)
#endif

#ifdef KOVA_TRACE
// Read at startup, before any user code, never on the walk path.
KOVA_STATE enum { KOVA_WALK_OOM_OFF, KOVA_WALK_OOM_FIRST, KOVA_WALK_OOM_LATER } kova_walk_oom;
#endif

KOVA_COLD kova_walk_stack_oom(void *p, const char *at) {
    // The old scratch buffer still belongs to this walk. Nothing unwinds on
    // panic, so release it here; the values the walk was visiting are untouched.
    free(p);
    kova_panic("out of memory", at);
}

// Only value-walk and cleanup stacks use this entry. In development a probe can
// fail the inline-to-heap move or the next heap growth, independently of other allocations.
KOVA_RT void *kova_walk_stack_resize(void *p, size_t n, size_t size, const char *at) {
#ifdef KOVA_TRACE
    if (kova_walk_oom != KOVA_WALK_OOM_OFF &&
        kova_walk_oom == (p == NULL ? KOVA_WALK_OOM_FIRST : KOVA_WALK_OOM_LATER))
        kova_walk_stack_oom(p, at);
#endif
    void *q = kova_try_resize_items(p, n, size, at);
    if (q == NULL) kova_walk_stack_oom(p, at);
    return q;
}

// `xs[i]` of a `List`: an index past the last item panics with the numbers.
KOVA_RT_COLD kova_index_fail(size_t i, size_t len, const char *at) {
#ifdef KOVA_SYS_OWN_PRINTF
    // A single bounds check shouldn't link the whole formatter, floats included.
    static const char prefix[] = "index ", middle[] = " is out of range for a length of ";
    // kova_diag_digits writes backwards. Build the reason the same way, with no array of
    // parts to copy and no terminator to scan for.
    char reason[sizeof prefix - 1 + sizeof middle - 1 + 2 * KOVA_DIAG_DIGITS];
    char *const end = reason + sizeof reason;
    char *p = kova_diag_digits(end, len);
    p -= sizeof middle - 1;
    memcpy(p, middle, sizeof middle - 1);
    p = kova_diag_digits(p, i);
    p -= sizeof prefix - 1;
    memcpy(p, prefix, sizeof prefix - 1);
    kova_panic_parts(kova_diag_bytes(p, (size_t)(end - p)), at);
#else
    char reason[96];
    snprintf(reason, sizeof reason, "index %zu is out of range for a length of %zu", i, len);
    kova_panic(reason, at);
#endif
}

// `ptr::move_items(to, from, count)`, `std`'s own: `n` bytes, `count` items, from `from` to `to`,
// which may overlap. None skips the call: C's `memmove` takes no null pointer, an empty
// list's, even for no bytes.
KOVA_FN void kova_copy(void *to, const void *from, size_t n) {
    if (n != 0) memmove(to, from, n);
}

// `xs[a..<b] = src`: a run of `count` items given `n`.
KOVA_RT_COLD kova_copy_run_fail(size_t count, size_t n, const char *fix, const char *at) {
    char reason[512];
    snprintf(reason, sizeof reason, "a run of %zu item%s is given %zu: a copy needs a run of as many items as it copies, as `%s`", count, count == 1 ? "" : "s", n, fix);
    kova_panic(reason, at);
}

// `os::map_zeroed(n)`: `n` bytes of zeroed memory that are committed only as they are touched,
// or NULL (none for 0 bytes). A value read from it is 0 or what was written there, on every
// processor and from every thread, as no other use of the memory came before.
KOVA_RT void *kova_os_map_zeroed(size_t n, const char *at) {
    (void)at;
    return n == 0 ? NULL : kova_sys_map(n, 1);
}

// `os::unmap(p, n)`: frees what `os::map_zeroed(n)` gave.
KOVA_RT void kova_os_unmap(void *p, size_t n, const char *at) {
    (void)at;
    if (p != NULL) kova_sys_unmap(p, n);
}

// `os::find_byte(bytes, b)`: the index of the first `b` in the `count` bytes
// at `items`, or `count` when there is none.
KOVA_RT size_t kova_os_find_byte(const uint8_t *items, size_t count, uint8_t b, const char *at) {
    (void)at;
    return kova_find_byte(items, count, b);
}

// `os::find_control(bytes, a, b)`: the index of the first of the `count` bytes at `items` that
// is a control byte, below 0x20, or `a` or `b`; `count` when there is none.
KOVA_RT size_t kova_os_find_control(const uint8_t *items, size_t count, uint8_t a, uint8_t b, const char *at) {
    (void)at;
    return kova_find_control(items, count, a, b);
}

// `os::find(bytes, part)`: where the first match of the `n` bytes at `part`, one or more,
// starts in the `count` at `items`, or `count` when there is none (`find.h`).
KOVA_RT size_t kova_os_find(const uint8_t *items, size_t count, const uint8_t *part, size_t n, const char *at) {
    (void)at;
    return kova_find(items, count, part, n);
}

KOVA_RT size_t kova_os_find_field(const uint8_t *items, size_t count, const uint8_t *part, size_t n, const char *at) {
    (void)at;
    return kova_find_field(items, count, part, n);
}

// `os::find_last(bytes, part)`: where the last match starts, else `count`. For one byte, a loop
// over up to 16, where it costs no more than the search of `find.h`, and that search over more;
// for short parts, filter starts by both ends. For longer parts use a rolling hash of the window
// from the end and compare only where hashes agree. The hash is `uint32_t`, whose overflow wraps.
KOVA_RT size_t kova_os_find_last(const uint8_t *items, size_t count, const uint8_t *part, size_t n, const char *at) {
    (void)at;
    if (count < n) return count;
    if (n == 1) {
        if (count > 16) return kova_find_last_any(items, count, part[0] * 0x010101u);
        for (size_t i = count; i > 0; i--)
            if (items[i - 1] == part[0]) return i - 1;
        return count;
    }
    if (n >= 2 && n <= 16) return kova_find_last_short(items, count, part, n);
    const uint32_t prime = 16777619u;
    uint32_t want = 0, pow = 1, sq = prime;
    for (size_t i = n; i > 0; i--) want = want * prime + part[i - 1];
    for (size_t i = n; i > 0; i >>= 1) {
        if (i & 1) pow *= sq;
        sq *= sq;
    }
    const size_t last = count - n;
    uint32_t h = 0;
    for (size_t i = count; i > last; i--) h = h * prime + items[i - 1];
    if (h == want && memcmp(items + last, part, n) == 0) return last;
    for (size_t i = last; i > 0; i--) {
        h = h * prime + items[i - 1] - pow * items[i - 1 + n];
        if (h == want && memcmp(items + i - 1, part, n) == 0) return i - 1;
    }
    return count;
}

// A `String`: `len` bytes at `ptr`. Literals and heap strings end in a NUL that `len`
// doesn't count; a view need not. `cap` counts the allocation in bytes, including room
// for the NUL, or is zero when there is nothing to free. Even an empty String has a
// non-null `ptr`, so `?String` uses a null pointer instead of an extra tag. The compiler writes
// this layout: a size in a struct it shares with the runtime is a `size_t`, and what is 64 bits on
// every target a `uint64_t`.
typedef struct {
    const uint8_t *ptr;
    size_t len;
    size_t cap;
} kova_string;

KOVA_RT_COLD kova_panic_string(const kova_string *reason, const char *at) {
    kova_panic_parts(kova_diag_bytes(reason->ptr, reason->len), at);
}

_Static_assert(offsetof(kova_string, cap) == 2 * sizeof(size_t) && sizeof(kova_string) == 3 * sizeof(size_t),
    "native String descriptor ABI");

// A slice as native code passes one by address to the runtime's `std::os` entries, whose
// bodies read its items and count: of bytes to fill, of bytes to read, of strings.
struct kova_native_mut_bytes { uint8_t *items; size_t count; };
struct kova_native_bytes { const uint8_t *items; size_t count; };
struct kova_native_strings { const kova_string *items; size_t count; };
_Static_assert(offsetof(struct kova_native_mut_bytes, count) == sizeof(size_t) && sizeof(struct kova_native_mut_bytes) == 2 * sizeof(size_t) &&
    offsetof(struct kova_native_bytes, count) == sizeof(size_t) && sizeof(struct kova_native_bytes) == 2 * sizeof(size_t) &&
    offsetof(struct kova_native_strings, count) == sizeof(size_t) && sizeof(struct kova_native_strings) == 2 * sizeof(size_t),
    "native slice descriptor ABI");

// `os::teddy_build(literals, table)`: the Teddy search for `literals` (each its length, 1 to 8,
// then its bytes) made in the `KOVA_TEDDY_WORDS` words at `table`; false where it can't be
// (`teddy.h`).
KOVA_RT bool kova_os_teddy_build(const struct kova_native_bytes *literals, uint64_t *table, const char *at) {
    (void)at;
    return kova_teddy_build(literals->items, (size_t)literals->count, (uint8_t *)table, KOVA_TEDDY_WORDS * sizeof *table) != 0;
}

// `os::byte_rank(b)`: how common `b` is in text, as the substring search ranks it (`find.h`).
KOVA_RT uint8_t kova_os_byte_rank(uint8_t b, const char *at) {
    (void)at;
    return kova_find_rank[b];
}

// `os::regex_skip(bytes, info, at, skips)`: std::regex's skip from a DFA state whose word is
// `info` (`os.kova` says what each part means): the first place at or after `at` where the
// state is left, or where a match can start, else `count`; `at` where there is no skip or the
// guard has turned skips off. All of it here, one call with few operands, as the same work
// written in std took registers the DFA's loops need.
enum { KOVA_SKIP_MADE = 3, KOVA_SKIP_PASSED = 4, KOVA_SKIP_OFF = 5, KOVA_SKIP_BLOCK = 6, KOVA_PREFILTER_TEXT = KOVA_TEDDY_WORDS };
// The word's own bytes skip (`std::regex`'s `skip_info`): its bytes, or the text's end where
// there are none.
#define KOVA_SKIP_BYTES 0x4000000u

// The guard, for both directions: after 40 skips that passed under 4 bytes each on average, 16
// for a prefilter's, off: the prefilter for the state's own bytes, counted afresh; those for
// nothing.
static inline void kova_regex_skip_guard(size_t *k, size_t passed, uint32_t kind, uint32_t info) {
    k[KOVA_SKIP_MADE] += 1;
    k[KOVA_SKIP_PASSED] += passed;
    if (k[KOVA_SKIP_MADE] >= 40 && k[KOVA_SKIP_PASSED] < (kind != 0 ? 16 : 4) * k[KOVA_SKIP_MADE]) {
        memset(k, 0, KOVA_SKIP_BLOCK * sizeof *k);
        k[KOVA_SKIP_OFF] = kind != 0 && (info & KOVA_SKIP_BYTES) != 0 ? 1 : 2;
    }
}

KOVA_RT size_t kova_os_regex_skip(const uint8_t *items, size_t count, uint32_t info, size_t at, size_t *k, const char *site) {
    uint32_t kind = info & 0x18000000u;
    if (at > count) kova_panic("regex: a skip's place is past the text", site);
    if (k[KOVA_SKIP_OFF] > 0) {
        // The prefilter is off: the state's own bytes, if they aren't too.
        if (kind == 0 || k[KOVA_SKIP_OFF] > 1) return at;
        kind = 0;
    }
    size_t best;
    if (kind == 0) {
        // Every state that skips has its own bytes: the three at once, so a search passes
        // only the bytes the DFA would have read, whichever state it is in.
        if ((info & KOVA_SKIP_BYTES) == 0) return at;
        best = (info >> 24 & 3) == 0 ? count : at + kova_find_any(items + at, count - at, info & 0xFFFFFFu);
    } else {
        const uint64_t *block;
        memcpy(&block, &k[KOVA_SKIP_BLOCK], sizeof block);
        if (k[0] <= at)
            k[0] = kind == 0x08000000u ? at + kova_find(items + at, count - at, (const uint8_t *)(block + KOVA_PREFILTER_TEXT + 1), (size_t)block[KOVA_PREFILTER_TEXT])
                                       : kova_teddy_find((const struct kova_teddy *)(const void *)block, items, count, at);
        best = k[0];
    }
    kova_regex_skip_guard(k, best - at, kind, info);
    return best;
}

// `os::regex_skip_back(bytes, info, at, skips)`: the reverse DFA's skip back from `at`: just
// after the last of the word's bytes before `at`, else 0; `at` where there is no skip or the
// guard has turned skips off, the same guard as `kova_os_regex_skip`'s.
KOVA_RT size_t kova_os_regex_skip_back(const uint8_t *items, size_t count, uint32_t info, size_t at, size_t *k, const char *site) {
    if (at > count) kova_panic("regex: a skip's place is past the text", site);
    if (k[KOVA_SKIP_OFF] > 1 || (info & KOVA_SKIP_BYTES) == 0) return at;
    size_t best = 0;
    if ((info >> 24 & 3) != 0) {
        const size_t j = kova_find_last_any(items, at, info & 0xFFFFFFu);
        if (j < at) best = j + 1;
    }
    kova_regex_skip_guard(k, at - best, 0, info);
    return best;
}

// A string literal, whose bytes `s`, of length `n`, C ends with a NUL.
#define KOVA_STRING(s, n) ((kova_string){(const uint8_t *)(s), (n), 0})

// `ptr::read_string(p)`: the bytes at `p` up to its NUL, copied into a string that owns
// them; all zeros, a `?String`'s null, for `NULL`.
__attribute__((unused)) static kova_string kova_read_string(const void *p) {
    if (p == NULL) return (kova_string){0};
    size_t n = strlen(p);
    uint8_t *b = kova_resize(NULL, n + 1, 1, "a string read from C");
    memcpy(b, p, n + 1);
    return (kova_string){b, n, n + 1};
}

// The seed for standard library hashing. Programs set it at startup, tests to their own seed,
// before any body runs, and their code reads this word itself; libraries initialize it on the
// first call to `kova_os_hash_seed` or `kova_os_hash_bytes`, which their code makes instead.
KOVA_EXPORT uint64_t kova_hash_seed;
// Four keys drawn from the seed when it is set, for `kova_os_hash_bytes`.
KOVA_STATE uint64_t kova_hash_keys[4];

// Test binaries prefix `debug_print` lines with `KOVA_DEBUG_MARK` so the runner can show
// them even when a test passes and its ordinary output is hidden.
KOVA_EXPORT bool kova_testing;
#define KOVA_DEBUG_MARK '\x1e'

// A stack overflow is a panic. Each stack ends in a guard page; a frame larger than a page
// probes each page on entry (`-fstack-clash-protection`) so it cannot skip the guard. Each
// thread running program code or a lookup has the OS set aside room for the fault's handler
// (`kova_sys_faults_thread`).

// Every stack the runtime makes for the program's code is 8 MiB: a thread's that runs tasks,
// simulated worlds or `#c(blocks)` calls (`kova_sys_thread_start`) and a fiber's. The C
// library's default is 128 KiB with musl, glibc's is the stack limit, or 2 MiB with none, and
// macOS's 512 KiB, so a recursion that fits in one task would overflow in another build's,
// host's or shell's. It is address space: a page is backed only once touched. Below it the C
// library's guard page, or the fiber's own.
#define KOVA_STACK_SIZE ((size_t)8 << 20)

// The top of this thread's stack, near enough: where its frames were as it first ran the
// program's code or a lookup (start-up, `kova_stack_start`); 0 on a thread that hasn't.
KOVA_LOCAL(uintptr_t, kova_stack_top)
#define kova_stack_top (*kova_stack_top_here())

// A worker may run both tasks and lookups. This names only the active lookup (`net.h`).
KOVA_LOCAL(volatile int, kova_in_dns_lookup)
#define kova_in_dns_lookup (*kova_in_dns_lookup_here())

// How far below its top a fault is on a thread's stack: the larger of the main thread's stack
// and `KOVA_STACK_SIZE` (another's), and 1 MiB below it, the most a kernel leaves free below the
// main thread's.
KOVA_STATE uintptr_t kova_stack_reach;

// A compiler worker has a larger stack than the runtime creates. Include its guard
// page in the reach, without widening the fault range on any other thread.
KOVA_LOCAL(uintptr_t, kova_worker_reach)
#define kova_worker_reach (*kova_worker_reach_here())

KOVA_FN uintptr_t kova_native_reach(void) {
    return kova_worker_reach != 0 ? kova_worker_reach : kova_stack_reach;
}

// Notes this thread's stack's top, and has the OS set aside room for the fault's handler; false
// where it has none to give. A library has no such handler, and sets nothing aside: it would be
// its host's thread's until that ends, perhaps after the library is unloaded.
__attribute__((noinline, unused)) static bool kova_stack_set(void) {
    kova_stack_top = (uintptr_t)__builtin_frame_address(0);
#ifdef KOVA_TRACE
    kova_stack_hi_set();
#endif
#ifdef KOVA_LIBRARY
    return true;
#else
    return kova_sys_faults_thread();
#endif
}

// As a task or lookup starts: a reused thread keeps what its first job set.
__attribute__((always_inline, unused)) static inline void kova_stack_start(void) {
    if (__builtin_expect(kova_stack_top == 0, 0)) kova_stack_set();
}

// A stack overflow's panic. A development build traces the innermost call (`trace.h`),
// except in a DNS lookup, which has no Kova frames. Without a trace, only write and abort (`kova_sys_abort`).
__attribute__((noreturn, unused)) static void kova_panic_overflow(void) {
#ifdef KOVA_TRACE
    if (!kova_in_dns_lookup) kova_trace_overflow();
#endif
    kova_panic_begin();
    const char *reason = kova_in_dns_lookup      ? "stack overflow in a DNS lookup"
                         : kova_task_now != NULL ? "stack overflow in a task (a development build names the line)"
                         : kova_testing          ? "stack overflow in the test (a development build names the line)"
                                                 : "stack overflow in main (a development build names the line)";
    const struct kova_sys_part text = kova_diag_text(reason);
    kova_panic_note(text);
    kova_tty_put_back();
    kova_panic_line(text, NULL);
    kova_sys_abort();
}

// ThreadSanitizer keeps its own call stack for each thread and fiber: 64Ki entries with no
// end check. Under `--sanitize=thread` each native call pushes one (`native_tsan.h`), so a
// recursion of small frames on a 16 MiB stack ran past it before reaching the guard page,
// overwriting TSan's own state with return addresses: TSan's next event then faulted off the
// stack, and the process died by that fault instead of this panic. Native calls count their
// depth and panic as a stack overflow past 32Ki, leaving the other half for the runtime's,
// C's and the sanitizer's own entries. A fiber keeps its own count (`kova_io_save`).
#if __has_feature(thread_sanitizer)
#define KOVA_CALL_DEPTH_MAX 32768u
#define kova_call_depth (kova_state_here()->call_depth)
#endif

// The least room `stack::is_low` calls enough.
#ifndef KOVA_STACK_LOW
#define KOVA_STACK_LOW ((size_t)256 << 10)
#endif

// The stack this thread last asked about (`kova_stack_left`), its own or a fiber's, still mapped:
// `room` bytes of it are above `low`, which is `KOVA_STACK_LOW` above its lowest address; zeros
// before the first ask. The stack pointer is in it only while the thread runs on it, so a switch to
// another stack needs no store here: the next ask finds it out.
struct kova_stack_room {
    uintptr_t low;
    size_t room;
};
KOVA_LOCAL(struct kova_stack_room, kova_stack_asked)
#define kova_stack_asked (*kova_stack_asked_here())

#ifdef KOVA_CPU_FIBERS
// Main can change threads and can run epoll, which evicts the cached room.
// Only main uses these bounds, saved before it first leaves its thread.
static struct kova_stack kova_main_bounds;
#endif

// Notes the stack that holds `at`; false where that is one C switched to itself, or none the
// system knows.
__attribute__((noinline, unused)) static bool kova_stack_find(uintptr_t at) {
    struct kova_stack s;
#ifdef KOVA_TASKS_SUSPEND
    const struct kova_fiber_guard *guard = kova_io_guard;
    if (guard != NULL) s = (struct kova_stack){guard->lo + guard->size, KOVA_STACK_SIZE};
    else
#endif
    {
        const struct kova_sys_c_error saved = kova_sys_c_error();
#ifdef KOVA_CPU_FIBERS
        if (kova_state_here()->cpu_on != NULL && kova_main_bounds.size != 0) s = kova_main_bounds;
        else
#endif
        s = kova_sys_stack();
        kova_sys_c_error_restore(saved);
    }
    if (at - s.lo >= s.size) return false;
    kova_stack_asked = (struct kova_stack_room){s.lo + KOVA_STACK_LOW, s.size > KOVA_STACK_LOW ? s.size - KOVA_STACK_LOW : 0};
    return true;
}

// The bytes of the running stack below `at`, an address in the caller's frame; 0 where the
// stack's end isn't known. Exact on every stack, a host's too, where `kova_stack_top` and
// `kova_stack_reach` say only whether a fault may be an overflow.
__attribute__((unused)) static size_t kova_stack_left(uintptr_t at) {
    const struct kova_stack_room *s = &kova_stack_asked;
    if (at - s->low >= s->room && !kova_stack_find(at)) return 0;
    return at - (s->low - KOVA_STACK_LOW);
}

// Off the noted room: low on that stack, or on another.
__attribute__((noinline, unused)) static bool kova_stack_low_ask(void) {
    const uintptr_t at = kova_stack_pointer();
    // Asked again while low, as in each call on the way back up: no system call. An address this
    // near above a stack's end is low on whichever stack it is.
    if (at - (kova_stack_asked.low - KOVA_STACK_LOW) < KOVA_STACK_LOW) return true;
    return kova_stack_left(at) < KOVA_STACK_LOW;
}

// `os::stack_low()`: whether less than 256 KiB is left (`stack::is_low`). One unsigned test covers
// both ends of the room, as programs ask at every call of a recursion. Under ThreadSanitizer
// also with fewer than 8Ki calls left of those its own stack holds: 256 KiB of frames of 32
// bytes, about the smallest.
KOVA_RT bool kova_os_stack_low(void) {
#if __has_feature(thread_sanitizer)
    if (kova_call_depth > KOVA_CALL_DEPTH_MAX - 8192u) return true;
#endif
    if (__builtin_expect(kova_stack_pointer() - kova_stack_asked.low < kova_stack_asked.room, 1)) return false;
    return kova_stack_low_ask();
}

// `os::js_call()`: a system whose programs run beside JavaScript names the function in its `system.h`.
KOVA_RT uint32_t kova_os_js_call(const uint64_t *arguments, uint64_t *given, uint32_t module, uint32_t function,
                                 const char *at) {
    (void)at;
#ifdef KOVA_SYS_JS_CALL
    return KOVA_SYS_JS_CALL(arguments, given, module, function);
#else
    (void)arguments, (void)given, (void)module, (void)function;
    return 3;
#endif
}

// `os::js_filter()`: `run` answers for `Listen.only`, inside an event.
KOVA_RT void kova_os_js_filter(void *run, const char *at) {
#ifdef KOVA_SYS_JS_CALL
    (void)at;
    kova_sys_js_filter((uint32_t (*)(uint32_t, uint32_t))run);
#else
    (void)run;
    kova_panic("only a page can listen for events", at);
#endif
}

// `os::js_start()`: runs `run(call)`, a C function, as a task of its own, which nothing in the program waits for.
KOVA_RT void kova_os_js_start(void *run, void *call, const char *at) {
#ifdef KOVA_SYS_JS_START
    KOVA_SYS_JS_START((void (*)(void *))run, call, at);
#else
    (void)run, (void)call;
    kova_panic("only a page can start a call that it waits for", at);
#endif
}

// A fault on this thread's stack, below its top, is a stack overflow, a panic; one while the
// thread prints a panic prints the rest of that panic (`kova_panic_at`). For any other fault it
// returns, and the OS gives it to whoever handled it before (`kova_sys_faults_start`).
__attribute__((unused)) static void kova_on_fault(const struct kova_sys_fault *fault) {
    const uintptr_t addr = fault->address;
#ifdef KOVA_TRACE
    // A panic's trace starts where the fault interrupted the thread: in the program, or, as
    // the thread printed a panic, in the runtime's own frames, which a trace walks past.
    if (kova_fault_record.regs == NULL) kova_fault_record = (struct kova_fault){fault, 0};
#endif
#ifdef KOVA_CHECKED_HEAP
    kova_heap_fault(addr);
#endif
#ifdef KOVA_TASKS_SUSPEND
    const struct kova_fiber_guard *guard = kova_io_guard;
#endif
    const bool overflow =
#ifdef KOVA_TASKS_SUSPEND
        guard != NULL ? addr - guard->lo < guard->size :
#endif
        kova_stack_top != 0 && addr < kova_stack_top && kova_stack_top - addr <= kova_native_reach();
    if (overflow) {
#ifdef KOVA_TRACE
        // The stack pointer may already be below the stack's lowest readable page: C built
        // without page probes, as a sanitizer's runtime is, moves it down a whole frame before
        // the frame's first store faults. A trace that read from there would fault again in
        // this handler, and the process would die by that fault instead of the panic. The trace
        // reads nothing below the lowest readable page above the fault, every frame and the
        // rest of the stack being above it: the page just above, where the frame was of a page
        // or less or probed each page, else one the system says can be read.
        if (kova_fault_record.regs == fault) {
            const uintptr_t page = kova_sys_page(), hi = kova_trace_hi(addr, true);
            uintptr_t floor = (addr | (page - 1)) + 1;
            // If even the handler's own stack can't be probed, don't try every page of the stack.
            while (floor < hi && !kova_sys_readable(floor)) {
                if (!kova_sys_readable((uintptr_t)&floor)) {
                    floor = hi;
                    break;
                }
                floor += page;
            }
            kova_fault_record.floor = floor;
        }
#endif
        if (kova_panic_at == NULL) kova_panic_overflow();
        kova_tty_put_back();
        if (kova_panic_reason.p != NULL) {
            // The note may be what overflowed: it is written again, whole.
            kova_panic_note(kova_panic_reason);
            kova_panic_line(kova_panic_reason, kova_panic_at);
        }
#ifdef KOVA_TRACE
        kova_trace(&kova_panic_diag, kova_panic_at);
#endif
        kova_sys_abort();
    }
#ifdef KOVA_TRACE
    kova_fault_record.regs = NULL;
#endif
}

// What start-up does before `main`, or a test, runs: the OS's own part (`kova_sys_start`), and a
// stack overflow made a panic. A library does neither: both are its host's.
KOVA_RT void kova_start(void) {
    const size_t main_stack = kova_sys_start(kova_testing);
#ifdef KOVA_TRACE
    const char *walk_fault = getenv("KOVA_INTERNAL_WALK_GROWTH_OOM");
    if (walk_fault != NULL && strcmp(walk_fault, "first") == 0) kova_walk_oom = KOVA_WALK_OOM_FIRST;
    else if (walk_fault != NULL && strcmp(walk_fault, "later") == 0) kova_walk_oom = KOVA_WALK_OOM_LATER;
    else kova_walk_oom = KOVA_WALK_OOM_OFF;
#endif
    kova_stack_reach = (main_stack > KOVA_STACK_SIZE ? main_stack : KOVA_STACK_SIZE) + ((uintptr_t)1 << 20);
    kova_stack_top = (uintptr_t)__builtin_frame_address(0);
#ifdef KOVA_TRACE
    kova_stack_hi_set();
#endif
    kova_sys_faults_start(kova_on_fault);
}

// 64 of the system's random bits for the hash seed, read once; where it gives none, as under
// a filter that refuses the call, what someone who sends the program keys can't know stands in for
// them, each filling bits the others leave: the time of day's nanoseconds the low ones, a stack
// address, where the system moves stacks, the middle, and the time since the machine started the
// high ones. Two processes may get one seed: it has to be unknown, not unique. `random::fill` has no
// such fallback.
KOVA_FN uint64_t kova_system_entropy(void) {
    uint64_t bits;
    if (kova_sys_entropy((uint8_t *)&bits, sizeof bits) != 0) {
        int64_t seconds;
        const uint32_t nanos = kova_sys_wall(&seconds);
        bits = ((uint64_t)seconds * 1000000000u + nanos) ^ (uint64_t)(uintptr_t)&seconds ^ kova_sys_monotonic() << 32;
    }
    return bits;
}

// The `i`th key drawn from the seed: SplitMix64's output number `i` after it.
KOVA_FN uint64_t kova_hash_drawn(uint64_t seed, int i) {
    uint64_t z = seed + 0x9e3779b97f4a7c15u * (uint64_t)(i + 1);
    z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9u;
    z = (z ^ (z >> 27)) * 0x94d049bb133111ebu;
    return z ^ (z >> 31);
}

// Sets the seed and the keys drawn from it, before any other thread may hash.
KOVA_FN void kova_hash_set(uint64_t seed) {
    kova_hash_seed = seed;
    for (int i = 0; i < 4; i++) kova_hash_keys[i] = kova_hash_drawn(seed, i);
}

// Start-up reads the hash seed after `kova_start` where the program can hash: the system's
// random bits.
KOVA_RT void kova_start_hash(void) {
    // Read into a local: with its address never taken, the C compiler knows no store
    // through a pointer changes `kova_hash_seed`, and keeps it in a register in a loop.
    const uint64_t seed = kova_system_entropy();
    kova_hash_set(seed);
}

// A test's start-up sets its own seed instead, the one its simulated world takes too: derived
// from its name, or `--seed`'s, so every run of the test hashes alike and its pass can be reused.
KOVA_RT void kova_start_test_hash(uint64_t seed) {
    kova_hash_set(seed);
}

// A library (`KOVA_LIBRARY`) has no start-up: C may call it first from any thread, and two at
// once, so the first hash sets the seed, and no thread waits for another to: one that forks
// meanwhile leaves its child without the others, and a wait for them would never end. The seed
// is the first that a thread stores where there was none, 0. Every thread that finds no keys
// draws them from it, so all of them store the same four, and each marks them ready once its
// own are stored (release, read with acquire). One may still store as another reads, so every
// access to the seed and the keys is atomic, relaxed.
#ifdef KOVA_LIBRARY
_Static_assert(__atomic_always_lock_free(sizeof(uint64_t), 0), "a thread lost to a fork mustn't hold a lock of the C compiler's on the hash seed");
KOVA_STATE bool kova_hash_ready;

// A test that includes the runtime source can define it first, to run between the seed's
// store and the keys'.
#ifndef KOVA_HASH_SEEDED
#define KOVA_HASH_SEEDED() ((void)0)
#endif

__attribute__((cold, noinline, unused)) static uint64_t kova_hash_first(void) {
    const struct kova_sys_c_error saved = kova_sys_c_error();
    uint64_t seed = __atomic_load_n(&kova_hash_seed, __ATOMIC_RELAXED);
    if (seed == 0) {
        uint64_t mine = kova_system_entropy();
        if (mine == 0) mine = 1;
        if (__atomic_compare_exchange_n(&kova_hash_seed, &seed, mine, false, __ATOMIC_RELAXED, __ATOMIC_RELAXED)) seed = mine;
    }
    KOVA_HASH_SEEDED();
    for (int i = 0; i < 4; i++) __atomic_store_n(&kova_hash_keys[i], kova_hash_drawn(seed, i), __ATOMIC_RELAXED);
    __atomic_store_n(&kova_hash_ready, true, __ATOMIC_RELEASE);
    kova_sys_c_error_restore(saved);
    return seed;
}
#endif

// The count of `kova_os_next_id`'s calls so far, from any thread: a static, so a library, which
// has no start-up, needs none either.
KOVA_STATE uint32_t kova_next_id;

// The count of calls before this one, times 2^32 / the golden ratio (Fibonacci hashing), so
// the first call gives 0 and ids next to each other differ in their high bits.
KOVA_RT uint32_t kova_os_next_id(const char *at) {
    (void)at;
    return __atomic_fetch_add(&kova_next_id, 1, __ATOMIC_RELAXED) * 2654435769u;
}

// Compiled code reads it as a pure value: once per body, outside its loops.
KOVA_RT uint64_t kova_os_hash_seed(void) {
#ifdef KOVA_LIBRARY
    const uint64_t seed = __atomic_load_n(&kova_hash_seed, __ATOMIC_RELAXED);
    return __builtin_expect(seed != 0, 1) ? seed : kova_hash_first();
#else
    return kova_hash_seed;
#endif
}

KOVA_FN uint64_t kova_hash_key(int i) {
#ifdef KOVA_LIBRARY
    return __atomic_load_n(&kova_hash_keys[i], __ATOMIC_RELAXED);
#else
    return kova_hash_keys[i];
#endif
}

// The 128-bit product of `a` and `b`, its halves combined by exclusive or.
KOVA_FN uint64_t kova_hash_fold(uint64_t a, uint64_t b) {
    const unsigned __int128 r = (unsigned __int128)a * b;
    return (uint64_t)r ^ (uint64_t)(r >> 64);
}

KOVA_FN uint64_t kova_hash_r8(const uint8_t *p) {
    uint64_t v;
    memcpy(&v, p, 8);
    return v;
}

KOVA_FN uint64_t kova_hash_r4(const uint8_t *p) {
    uint32_t v;
    memcpy(&v, p, 4);
    return v;
}

// `os::hash_bytes(bytes)`: the hash of a `String` and of an array of integers, 16 bytes a
// step, in wyhash's style. Up to 16 bytes are read as two words that overlap where there are
// fewer, and a longer run is folded 16 bytes at a time, its last 16 read whole, overlapping
// the step before. Every multiply has a key on both sides, so bytes chosen to make one side
// zero, and so every hash alike, are chosen against keys the program can't see; the length
// goes into the last step, so runs that read the same words differ. It reads only the
// `count` bytes at `items`.
KOVA_RT uint64_t kova_os_hash_bytes(const uint8_t *items, size_t count) {
#ifdef KOVA_LIBRARY
    if (__builtin_expect(!__atomic_load_n(&kova_hash_ready, __ATOMIC_ACQUIRE), 0)) kova_hash_first();
#endif
    const uint64_t k1 = kova_hash_key(1);
    uint64_t a, b, s = kova_hash_key(0);
    if (count <= 16) {
        if (count >= 8) {
            a = kova_hash_r8(items);
            b = kova_hash_r8(items + count - 8);
        } else if (count >= 4) {
            a = kova_hash_r4(items);
            b = kova_hash_r4(items + count - 4);
        } else if (count > 0) {
            a = (uint64_t)items[0] << 16 | (uint64_t)items[count >> 1] << 8 | items[count - 1];
            b = 0;
        } else {
            a = 0;
            b = 0;
        }
    } else {
        const uint8_t *p = items;
        size_t left = count;
        do {
            s = kova_hash_fold(kova_hash_r8(p) ^ k1, kova_hash_r8(p + 8) ^ s);
            p += 16;
            left -= 16;
        } while (left > 16);
        a = kova_hash_r8(p + left - 16);
        b = kova_hash_r8(p + left - 8);
    }
    const unsigned __int128 r = (unsigned __int128)(a ^ k1) * (b ^ s);
    return kova_hash_fold((uint64_t)r ^ kova_hash_key(2) ^ count, (uint64_t)(r >> 64) ^ kova_hash_key(3));
}

