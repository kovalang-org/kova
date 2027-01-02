// Runtime entry points shared by native code: each `KOVA_RT` name is exported (`os/sys.h`).
#define KOVA_EXPORT __attribute__((visibility("default")))
// GCC takes a function whose locks are atomics to leave every other `static` as it was, and keeps
// what it read of one across a call that waits for another thread (its bug 115802).
#if defined(__GNUC__) && !defined(__clang__)
#pragma GCC optimize("no-ipa-reference")
#endif
#define KOVA_RUNTIME_HEAPS 1
#include "prelude.h"
#include "core/aligned_heap.h"
#ifdef KOVA_TRACE
#include "core/trace.h"
#endif
#include "core/checked_heap_roots.h"

// A program linked with the static bundle (`KOVA_BUNDLED_HEAP`) compares bytes with
// `core/compare.h`, moves them with `core/move.h` and fills them with `core/fill.h`: these
// definitions come before the bundle's. They are weak, as the bundle's are, so a program's own C
// may define the same names. A library keeps its host's, which it must not replace. A sanitized
// development build, which compiles the runtime unoptimised, keeps the bundle's too: unoptimised,
// the compare takes twice the bundle's time on 5 bytes and saves only a fifth on 4 KiB.
#if defined(KOVA_BUNDLED_HEAP) && !defined(KOVA_LIBRARY) && defined(__OPTIMIZE__)
__attribute__((weak)) int memcmp(const void *a, const void *b, size_t n) {
    return kova_compare(a, b, n, 1);
}

__attribute__((weak)) int bcmp(const void *a, const void *b, size_t n) {
    return kova_compare(a, b, n, 0);
}

__attribute__((weak)) KOVA_MOVE_FN void *memmove(void *to, const void *from, size_t n) {
    kova_move(to, from, n);
    return to;
}

// Without `restrict`, the C compiler keeps `kova_move`'s order of loads and stores here too, so
// a copy between ranges that overlap moves as `memmove` does.
__attribute__((weak)) KOVA_MOVE_FN void *memcpy(void *to, const void *from, size_t n) {
    kova_move(to, from, n);
    return to;
}

__attribute__((weak)) KOVA_FILL_FN void *memset(void *to, int byte, size_t n) {
    kova_fill(to, (uint8_t)byte, n);
    return to;
}
#endif

// The static checking link uses this same runtime object without the heap archive.
#ifdef KOVA_BUNDLED_HEAP
extern bool kova__mi_fresh_zero(void *) __attribute__((weak));
#define kova_heap_fresh_zero(p) (kova__mi_fresh_zero && kova__mi_fresh_zero(p))
#endif

// Only for a new, large ordinary allocation on this thread. Ask before the first write:
// a reused block needs just n bytes filled, never the rest of its size class.
KOVA_RT void kova_fill_fresh(void *p, int32_t byte, size_t n) {
#ifdef kova_heap_fresh_zero
    if (byte == 0 && !kova_heap_on && kova_heap_fresh_zero(p)) return;
#endif
    memset(p, byte, n);
}

#if defined(KOVA_SYS_STACK_SECTION) || defined(KOVA_SYS_STACK_LABEL) // Where the compiler itself runs.
// Private to the system-linked compiler, including its C library. Libraries
// run on pthreads, but still need the sanitizer depth check and worker setup.
// Return -1 to check the pthread bounds, otherwise whether to change stacks.
static int kova_fiber_low(uintptr_t at) {
    (void)at;
#if __has_feature(thread_sanitizer)
    // Small frames can exhaust the sanitizer's call stack before the native one.
    if (kova_call_depth >= KOVA_CALL_DEPTH_MAX / 2) return 1;
#endif
#ifdef KOVA_TASKS_SUSPEND
    const struct kova_fiber_guard *guard = kova_io_guard;
    if (guard != NULL) {
        const uintptr_t left = at - (guard->lo + guard->size);
        return left >= KOVA_STACK_SIZE || left < KOVA_STACK_SIZE / 2;
    }
#endif
    return -1;
}

static bool kova_register_worker_stack(uintptr_t top, size_t reach) {
    if (!kova_stack_set()) return false;
    kova_stack_top = top;
    kova_worker_reach = reach;
    return true;
}

struct kova_stack_hooks {
    int (*fiber_low)(uintptr_t);
    bool (*register_worker)(uintptr_t, size_t);
    void (**panic_first)(void);
};

// ELF libraries bind the section start locally at the partial link, before
// another library or the host program can supply a different runtime's table.
#ifdef KOVA_SYS_STACK_LABEL
const struct kova_stack_hooks kova_compiler_stack KOVA_SYS_STACK_LABEL
#else
__attribute__((used, section(KOVA_SYS_STACK_SECTION)))
static const struct kova_stack_hooks kova_compiler_stack
#endif
    = {kova_fiber_low, kova_register_worker_stack, &kova_panic_first};
#endif

// Install the program's signal dispositions before checking can fail. No Kova
// allocations occur before the checking heap takes over (including argv). A runtime
// linked with checking on has it on from its first allocation.
KOVA_RT void kova_start_checked(void) {
    kova_start();
#ifndef KOVA_LINK_CHECKED_HEAP
    if (!kova_heap_check_start()) kova_panic("could not start the checking heap", "start-up");
#endif
}

// A checked static entry and both system-cc wrappers finish before returning to libc.
KOVA_RT int kova_native_status(int rc) {
#ifdef KOVA_SYS_MAIN_RETURN
    KOVA_SYS_MAIN_RETURN();
#endif
    return kova_heap_check_end() ? rc : 1;
}

// Each test runs in its own process, with one entry. The `try` hands off
// its formatted error before the ordinary return unwinds the iterator chain.
static struct {
    const char *at;
    kova_string text;
} kova_test_error;
#ifdef KOVA_TRACE
static struct kova_error_trace kova_reported_error;
#endif

KOVA_RT void kova_native_record_test_error(const kova_string *text, const char *at) {
    kova_test_error.at = at;
    kova_test_error.text = *text;
}

#ifdef KOVA_TRACE
// Main's formatter and the returning test's cleanup can themselves handle
// errors. Pin the trace at the boundary, before they write to the log.
KOVA_RT void kova_error_trace_capture(uint32_t tag) {
    kova_error_read(&kova_reported_error, tag);
}
#endif

KOVA_RT int kova_native_test_status(void) {
    int status = 0;
    if (kova_test_error.at) {
        kova_string error = kova_test_error.text;
        const char *at = kova_test_error.at;
        char buf[KOVA_POSITION_BYTES];
        const struct kova_sys_part position = kova_position(&at, buf);
        struct kova_diag d = {0};
        KOVA_DIAG_RECORD(&d, kova_diag_text("an error left the test through the `try` at "),
                         kova_diag_text(at), position, kova_diag_text(": "),
                         kova_diag_bytes(error.ptr, error.len), kova_diag_text("\n"));
#ifdef KOVA_TRACE
        kova_error_print(&d, &kova_reported_error);
#endif
        kova_drop_string(&error);
        kova_test_error.at = NULL;
        kova_tty_put_back();
        status = 1;
    }
    return kova_native_status(status);
}

struct kova_native_world { struct kova_io_words root; };

KOVA_RT void *kova_native_test_world(uint64_t seed, const char *testdata) {
    const char *at = "the test runner";
    void *world = kova_os_sim_new(seed, at);
    const uint8_t failure = kova_testdata_load(world, testdata, at);
    if (failure == 0) return world;
    fprintf(stderr, "could not load test data at `%s`: %s\n", testdata, kova_failure_text(failure));
    kova_os_sim_drop(world, at);
    return NULL;
}

static bool kova_native_sim_body(void (KOVA_ABI *entry)(struct kova_native_world), uint64_t seed, const char *testdata) {
    void *world = kova_native_test_world(seed, testdata);
    if (world == NULL) return false;
    entry((struct kova_native_world){{world, NULL}});
    kova_os_sim_drop(world, "the end of the test");
    return true;
}

static void kova_native_test_begin(int argc, char **argv, bool checked_heap, uint64_t seed) {
    kova_testing = true;
    if (argc > 3 && argv[3][0]) {
        kova_panic_path = argv[3];
#ifdef KOVA_SYS_NOTE_AT
        KOVA_SYS_NOTE_AT(kova_panic_path);
#endif
    }
    if (checked_heap) kova_start_checked();
    else kova_start();
    kova_start_test_hash(seed);
}

// A test image, written or system-linked, carries every requested root; argv[1] selects
// one by its index, argv[2] is the test's seed. Each root has exactly one of the two entry forms.
struct kova_native_test_root {
    void (KOVA_ABI *plain)(void);
    void (KOVA_ABI *simulated)(struct kova_native_world);
};

KOVA_RT int kova_native_tests(int argc, char **argv, const struct kova_native_test_root *roots, size_t count, bool checked_heap) {
    if (argc < 2 || argv[1][0] < '0' || argv[1][0] > '9') return 2;
    char *end;
    unsigned long long index = strtoull(argv[1], &end, 10);
    if (*end != '\0' || index >= count) return 2;
    const uint64_t seed = argc > 2 ? strtoull(argv[2], NULL, 10) : 0;
    kova_native_test_begin(argc, argv, checked_heap, seed);
    const struct kova_native_test_root *root = &roots[index];
    if (root->simulated) {
        if (!kova_native_sim_body(root->simulated, seed, argc > 4 ? argv[4] : NULL))
            return kova_native_status(1);
    } else root->plain();
    return kova_native_test_status();
}

// A written program's `main` receives libc's argc/argv, `argc` never negative, and makes
// its `[]String` of `argc` descriptors here. Only the descriptor array belongs to `main`,
// which frees it; the strings borrow libc's buffers.
KOVA_RT const kova_string *kova_native_argv(int argc, char **argv) {
    size_t count = (size_t)argc;
    kova_string *items = kova_alloc(sizeof(*items) * (count ? count : 1), "start-up");
    for (size_t i = 0; i < count; i++) items[i] = (kova_string){(const uint8_t *)argv[i], strlen(argv[i]), 0};
    return items;
}


// x86 SSE has no fmod instruction.
KOVA_RT float kova_native_rem_f32(float a, float b) { return __builtin_fmodf(a, b); }
KOVA_RT double kova_native_rem_f64(double a, double b) { return __builtin_fmod(a, b); }

// Bind the runtime reductions: the exact total/order and the original panic site.
#define KOVA_NATIVE_SUM(T, N) \
    KOVA_RT T kova_core_slice_sum_##N(const void *items, size_t count, const char *at) { \
        return kova_sum_##N(items, count, at); \
    }
KOVA_NATIVE_SUM(float, f32)
KOVA_NATIVE_SUM(double, f64)
KOVA_NATIVE_SUM(uint8_t, u8)
KOVA_NATIVE_SUM(uint16_t, u16)
KOVA_NATIVE_SUM(uint32_t, u32)
KOVA_NATIVE_SUM(uint64_t, u64)
KOVA_NATIVE_SUM(size_t, usize)
KOVA_NATIVE_SUM(int8_t, i8)
KOVA_NATIVE_SUM(int16_t, i16)
KOVA_NATIVE_SUM(int32_t, i32)
KOVA_NATIVE_SUM(int64_t, i64)
KOVA_NATIVE_SUM(ptrdiff_t, isize)
#undef KOVA_NATIVE_SUM

KOVA_RT double kova_native_parse_f64(const kova_string *s) { return kova_parse_f64(*s); }

// Every free native code makes: the same heap as kova_alloc and kova_resize.
KOVA_RT void kova_free_alloc(void *p) { free(p); }

// Cold or library work shared with native code. Descriptor operations and
// the success path of checks are selected inline by the native target.
KOVA_RT void kova_native_read_string(kova_string *out, const void *p) {
    *out = kova_read_string(p);
}
KOVA_RT void kova_native_read_bytes(struct kova_bytes *out, const void *p, size_t n, const char *at) {
    *out = kova_read_bytes(p, n, at);
}
KOVA_RT int kova_native_compare_bytes(const uint8_t *left, size_t left_len, const uint8_t *right, size_t right_len) {
    return kova_cmp_bytes(left, left_len, right, right_len);
}
KOVA_RT void kova_native_clone_string(kova_string *out, const kova_string *value, const char *at) {
    *out = kova_clone_string(*value, at);
}
// A failed slice check in native code. `flags`: bit 0 a written start, bit 1 a
// written end, bit 2 an inclusive end. Panics with the range as written.
KOVA_RT_COLD kova_native_slice_fail(size_t len, size_t start, size_t end, size_t flags, const char *at) {
    kova_slice_range(len, flags & 1, start, flags & 2, end, flags & 4, at);
    kova_panic("slice check failed on a range in bounds", at);
}

KOVA_RT void kova_native_string_from_list(kova_string *out, const struct kova_bytes *in) {
    *out = kova_bytes_string(*in);
}

// Inline the append here too: every interpolation calls this entry.
KOVA_RT void kova_native_text_put(kova_string *o, const void *p, size_t n) {
    kova_text_append(o, p, n);
}

// Concrete cold/library operations that native code calls. Their
// ordinary C callers still get the inline versions from the prelude.
#define TEXT_HELPER(ret, name, params, args) \
    KOVA_RT ret kova_native_##name params { return kova_##name args; }
TEXT_HELPER(void, fmt_bool, (kova_string *o, bool v), (o, v))
TEXT_HELPER(void, fmt_f64, (kova_string *o, double v), (o, v))
TEXT_HELPER(void, fmt_i64, (kova_string *o, int64_t v), (o, v))
TEXT_HELPER(void, fmt_u64, (kova_string *o, uint64_t v), (o, v))
TEXT_HELPER(size_t, text_digits, (uint64_t v, bool sign), (v, sign))
TEXT_HELPER(void, fmt_padded, (kova_string *o, uint64_t v, bool sign, size_t width, int how, uint8_t fill),
            (o, v, sign, width, how, fill))
TEXT_HELPER(int, places, (size_t p, const char *at), (p, at))
TEXT_HELPER(void, fmt_fixed, (kova_string *o, double v, int n), (o, v, n))
TEXT_HELPER(void, fmt_radix, (kova_string *o, uint64_t v, unsigned base, int how), (o, v, base, how))
TEXT_HELPER(void, fmt_float, (kova_string *o, double v, bool single, bool omit), (o, v, single, omit))
TEXT_HELPER(void, fmt_exp, (kova_string *o, double v, bool single, int places, bool upper), (o, v, single, places, upper))
TEXT_HELPER(void, pretty, (kova_string *o, size_t start), (o, start))
TEXT_HELPER(void, plus, (kova_string *o, size_t start), (o, start))
TEXT_HELPER(void, pad_zeros, (kova_string *o, size_t start, size_t width, size_t prefix), (o, start, width, prefix))
TEXT_HELPER(void, pad, (kova_string *o, size_t start, size_t width, int how, const char *fill, size_t n), (o, start, width, how, fill, n))
TEXT_HELPER(void, pad_columns, (kova_string *o, size_t start, size_t width, int how, const char *fill, size_t n), (o, start, width, how, fill, n))
#undef TEXT_HELPER

KOVA_RT void kova_native_lit_string_ref(kova_string *o, const kova_string *s) {
    kova_lit_string(o, *s);
}

KOVA_RT void kova_native_append_hex_byte(kova_string *out, uint8_t byte) {
    char pair[2];
    kova_hex_byte(pair, byte);
    kova_text_put(out, pair, sizeof pair);
}

KOVA_RT void kova_native_fmt_pointer(kova_string *o, const void *p) {
    kova_fmt_radix(o, (uintptr_t)p, 16, 2);
}

KOVA_RT void kova_native_fmt_columns_ref(kova_string *o, const kova_string *s, size_t n) {
    kova_fmt_columns(o, *s, n);
}

KOVA_RT void kova_native_fmt_word_exp(kova_string *o, uint64_t word, bool signed_, int places, bool upper) {
    const bool negative = signed_ && (word >> 63) != 0;
    kova_fmt_exp_int(o, negative, negative ? 0 - word : word, places, upper);
}

// C's x? style is dynamically scoped, including inside std format methods.
KOVA_RT int kova_native_swap_lit_hex(int how) {
    const int saved = kova_lit_hex;
    kova_lit_hex = how;
    return saved;
}

KOVA_RT void kova_native_lit_int(kova_string *o, uint64_t v, unsigned bits, bool is_signed) {
    if (kova_lit_hex) {
        kova_fmt_radix(o, v & (UINT64_MAX >> (64 - bits)), 16, kova_lit_hex & 3);
    } else {
        const bool neg = is_signed && v > INT64_MAX;
        kova_fmt_int(o, neg, neg ? -v : v);
    }
}

// Take the buffer from the native entry after formatting (no test prefix).
KOVA_RT void kova_native_text_stderr(kova_string *o) {
    kova_diag_write(&(struct kova_diag){0}, o->ptr, o->len);
    kova_drop_string(o);
}

#ifdef KOVA_TRACE
KOVA_RT void kova_error_trace_stderr(kova_string *o) {
    struct kova_diag d = {0};
    kova_diag_write(&d, o->ptr, o->len);
    kova_error_print(&d, &kova_reported_error);
    kova_drop_string(o);
}
#endif

// Both ranges are already checked. Keep the length diagnostic and the
// overlap-safe copy in the same runtime operation.
KOVA_RT void kova_native_copy_run(void *to, size_t count, const void *from, size_t n, size_t stride,
                                 const char *fix, const char *at) {
    if (count != n) kova_copy_run_fail(count, n, fix, at);
    kova_copy(to, from, n * stride);
}

// Vector objects are contiguous scalar lanes. A count failure precedes any
// lane access, even for a padded load or a partial store.
KOVA_RT void kova_core_vector_length(size_t op, const char *type, size_t lanes, size_t n, const char *at) {
    switch (op) {
    case 0: if (n != lanes) kova_load_fail(type, lanes, n, at); break;
    case 1: if (n > lanes) kova_padded_fail(type, lanes, n, at); break;
    case 2: if (n != lanes) kova_store_fail(lanes, n, at); break;
    case 3: if (n > lanes) kova_partial_fail(lanes, n, at); break;
    case 4: if (n > lanes) kova_lanes_below_fail(type, lanes, n, at); break;
    }
}

KOVA_RT uint64_t kova_core_vector_sum_wide(const uint64_t *p, size_t n, bool is_signed, const char *type, const char *at) {
    if (is_signed) {
        __int128 sum = 0;
        for (size_t i = 0; i < n; i++) sum += (int64_t)p[i];
        if (sum < INT64_MIN || sum > INT64_MAX) kova_sum_fail(type, "i64", at);
        return (uint64_t)sum;
    }
    unsigned __int128 sum = 0;
    for (size_t i = 0; i < n; i++) sum += p[i];
    if (sum > UINT64_MAX) kova_sum_fail(type, "u64", at);
    return (uint64_t)sum;
}

// Lock storage is private to this ABI and never reaches the Kova graph.
// A shared hold is linked into the current task's read holds until release.
struct kova_native_hold {
    union {
        void *state;
        struct kova_rw_hold shared;
    };
    uint32_t mode;
};
// The backend reserves four aligned pointer words.
_Static_assert(sizeof(struct kova_native_hold) == 4 * sizeof(void *) &&
               _Alignof(struct kova_native_hold) == _Alignof(void *), "native lock storage ABI");
KOVA_RT void *kova_native_lock_acquire(struct kova_native_hold *hold, void *state,
                                      void *item, unsigned mode, const char *at) {
    hold->mode = mode;
    if (mode == 1) {
        hold->shared = (struct kova_rw_hold){ .state = state };
        kova_rwmutex_lock_shared(&hold->shared, at);
    } else {
        hold->state = state;
        if (mode == 0) kova_mutex_lock(state, at);
        else kova_rwmutex_lock(state, at);
    }
    return item;
}
KOVA_RT void kova_native_lock_release(struct kova_native_hold *hold) {
    if (hold->mode == 1) kova_rwmutex_unlock_shared(&hold->shared);
    else if (hold->mode == 0) kova_mutex_unlock(hold->state);
    else kova_rwmutex_unlock(hold->state);
}

// The foreign call stays on this thread. A synchronous callback runs Kova again
// and retakes the slot until it returns to C, including on a library worker.
#ifdef KOVA_LIBRARY
// Inlining the callback path into c_leave costs even ordinary exports a second
// __tls_get_addr for the waiter on x86-64 Linux. Keep the pause out of line.
__attribute__((noinline))
#endif
KOVA_RT void kova_native_cpu_pause(void) {
    kova_foreign_cpu = kova_cpu_pause();
}

KOVA_RT void kova_native_cpu_resume(void) {
    struct kova_cpu_slots *cpu = kova_foreign_cpu;
    kova_foreign_cpu = NULL;
    kova_cpu_resume(cpu);
}

KOVA_RT bool kova_native_c_enter(void) {
#ifdef KOVA_LIBRARY
    kova_library_enter();
#endif
    const bool reentry = kova_foreign_cpu != NULL;
    if (reentry) kova_native_cpu_resume();
    return reentry;
}

KOVA_RT void kova_native_c_leave(bool reentry) {
    if (reentry) kova_native_cpu_pause();
#ifdef KOVA_LIBRARY
    kova_library_leave();
#endif
}

// Generated Kova entries keep their ABI. Their activation is borrowed
// until completion; only the helper (or the direct entry) runs the body.
static bool kova_native_blocking_call(void (*run)(void *), void *args, const char *at) {
#ifdef KOVA_TASKS_SUSPEND
    return kova_io_c_call(run, args, at != NULL ? at : kova_caller);
#else
    (void)run;
    (void)args;
    (void)at;
    return false;
#endif
}

// A core entry takes its caller's site after its inputs. The pool thread
// starts it with the wrapper's site, as a direct call would.
typedef void (KOVA_ABI *kova_core_run)(void *, const char *);
struct kova_core_blocking {
    kova_core_run run;
    void *record;
    const char *at;
};

static void kova_core_blocking_run(void *data) {
    const struct kova_core_blocking *b = data;
    b->run(b->record, b->at);
}

KOVA_RT bool kova_core_blocking_call(kova_core_run run, void *record, const char *at) {
    struct kova_core_blocking b = {.run = run, .record = record, .at = at};
    return kova_native_blocking_call(kova_core_blocking_run, &b, at);
}

// Native task storage stays opaque to the compiler. The payload is the
// target's ordinary closure-context layout and contains no runtime header.
typedef bool (KOVA_ABI *kova_native_run)(void *, void *, const char *);
typedef void (KOVA_ABI *kova_native_publish)(void *, void *, const char *);
typedef void (KOVA_ABI *kova_native_result_drop)(void *, const char *);
struct kova_native_task {
    struct kova_task task;
    kova_native_run run;
    kova_native_result_drop drop, discard;
    kova_native_publish publish;
    size_t publish_offset, value_offset, error_tag;
    void *result;
#ifdef KOVA_TRACE
    uint32_t *result_tag; // NULL unless this worker returns a result union.
#endif
    void *site;
    unsigned char *payload;
};
_Static_assert(offsetof(struct kova_native_task, task) == 0, "native task header ABI");

static struct kova_group *kova_native_group_open(
    void *self, void (*start)(void *, void *), void *(*world)(void *),
    size_t limit, bool io_capable, const char *at
) {
    struct kova_group *g = kova_alloc(sizeof *g, at);
    kova_group_open(g, self, start, world(self), io_capable);
#ifdef KOVA_TASKS_SUSPEND
    kova_io_open(g, io_capable && g->world == NULL, at);
#endif
    kova_group_limit(g, limit, at);
    return g;
}

// A core group uses the same capability record and schedulers as the
// written `Cpu.start` and `Io.start`, without an indirect call to choose a
// scheduler on spawn: a real `Cpu` shares the pool, a real `Io` gives each
// task a thread, and a simulated world of either runs tasks in its turns.
static void *kova_core_world(void *self) {
    void *world;
    memcpy(&world, self, sizeof world);
    return world;
}

static void kova_core_cpu_start(void *self, void *job) {
    void *world = kova_core_world(self);
    if (world == NULL) kova_os_task_pool(job, kova_caller);
    else kova_os_sim_start(world, job, kova_caller);
}

static void kova_core_io_start(void *self, void *job) {
    void *world = kova_core_world(self);
    if (world == NULL) kova_os_task_thread(job, kova_caller);
    else kova_os_sim_start(world, job, kova_caller);
}

KOVA_RT struct kova_group *kova_core_group_open(void *cap, size_t limit, bool io, const char *at) {
    return kova_native_group_open(cap, io ? kova_core_io_start : kova_core_cpu_start, kova_core_world, limit, io, at);
}

// Whether the entry that takes one more argument for a trace has it, in the table of what generated code calls too.
#if defined KOVA_TRACE || defined KOVA_SYS_RELEASE_CHECKS_HEAP
#define KOVA_TRACED_ENTRIES 1
#endif

// `tag_offset_plus_one` is 0 for a result that is no union, and in a program without error traces.
KOVA_RT void *kova_native_task_prepare(struct kova_group *g, const void *captures,
                                      size_t size, const size_t *caps, size_t n,
                                      const char *at, size_t result_size,
                                      size_t error_tag, size_t alignment
#ifdef KOVA_TRACED_ENTRIES
                                      , size_t tag_offset_plus_one
#endif
                                      ) {
    // Captures and result share one allocation with the runtime header. Their
    // base and offsets must both honour the strictest checked carrier.
    if (alignment < 16) alignment = 16;
    size_t header = sizeof(struct kova_native_task);
#if defined KOVA_TRACED_ENTRIES && !defined KOVA_TRACE
    (void)tag_offset_plus_one;
#endif
#ifdef KOVA_TRACE
    // A failure can cross by first-error selection or by ordinary publication.
    if (tag_offset_plus_one != 0) header += sizeof(struct kova_error_trace);
#endif
    const size_t payload_offset = (header + alignment - 1) & ~(alignment - 1);
    const size_t result_offset = (size + alignment - 1) & ~(alignment - 1);
    const size_t end = result_offset + result_size;
    const size_t offset = (end + _Alignof(struct kova_narrowed) - 1) & ~((size_t)_Alignof(struct kova_narrowed) - 1);
    const size_t bytes = payload_offset + offset + n * sizeof(struct kova_narrowed);
    struct kova_native_task *r = alignment > 16 ? kova_resize_aligned(NULL, 1, bytes, at, alignment) : kova_alloc(bytes, at);
    r->payload = (unsigned char *)r + payload_offset;
    memcpy(r->payload, captures, size);
    r->result = result_size == 0 ? NULL : r->payload + result_offset;
    r->error_tag = error_tag;
#ifdef KOVA_TRACE
    r->result_tag = tag_offset_plus_one ? (void *)(r->payload + result_offset + tag_offset_plus_one - 1) : NULL;
#endif
    struct kova_narrowed *stops = (void *)(r->payload + offset);
    for (size_t i = 0; i < n; i++) {
        // Replace the captured address with the task-local narrowed copy.
        void *self;
        memcpy(&self, r->payload + caps[i], sizeof self);
        self = kova_narrow(&stops[i], self, g);
        memcpy(r->payload + caps[i], &self, sizeof self);
    }
    return r;
}

static void kova_native_task_run(struct kova_task *t) {
    struct kova_native_task *r = (void *)t;
#ifdef KOVA_TRACE
    // Each task starts a fresh trace, even when it runs on its group's waiting stack: the walk
    // ends at `run`'s frame, and the records are the task's own.
    struct kova_frame *outer = kova_top;
    kova_top = NULL;
#ifdef KOVA_TASKS_SUSPEND
    _Static_assert(sizeof(struct kova_io_site) == 2 * sizeof(char *) && _Alignof(struct kova_io_site) == _Alignof(char *),
                   "native task site ABI");
    kova_io_task_site(r->site);
#endif
    t->failed = r->run(r->payload, r->result, t->at);
    if (r->result_tag && *r->result_tag != 0)
        kova_error_read((void *)(r + 1), *r->result_tag);
    kova_top = outer;
#else
    t->failed = r->run(r->payload, r->result, t->at);
#endif
}

static void kova_native_task_drop(struct kova_task *t) {
    struct kova_native_task *r = (void *)t;
    r->drop(r->result, t->at);
}

static void kova_native_task_discard(struct kova_task *t) {
    struct kova_native_task *r = (void *)t;
    r->discard(r->payload, t->at);
}

KOVA_RT void kova_native_task_enqueue(struct kova_group *g, struct kova_native_task *r,
                                               kova_native_run run, const char *at,
                                               void *site, kova_native_result_drop drop,
                                               kova_native_result_drop discard, kova_native_publish publish,
                                               size_t publish_offset, size_t value_offset) {
    r->run = run;
    r->site = site;
    r->drop = drop;
    r->discard = discard;
    r->publish = publish;
    r->publish_offset = publish_offset;
    r->value_offset = value_offset;
    // kova_group_discard marks a pending task taken, without a result drop.
    kova_spawn(g, &r->task, kova_native_task_run, drop == NULL ? NULL : kova_native_task_drop,
               discard == NULL ? NULL : kova_native_task_discard, publish != NULL, at);
}

KOVA_RT struct kova_group *kova_native_group_wait(struct kova_group *g) {
    kova_group_wait(g);
    return g;
}

// Both operations require the caller to have waited. `failed` is stable
// after that wait; the compiler proves the failure edge and a single take.
KOVA_RT size_t kova_native_group_failed(const struct kova_group *g, size_t tag) {
    const struct kova_native_task *r = (const void *)g->failed;
    return r != NULL && (tag == 0 || r->error_tag == tag);
}

KOVA_RT const void *kova_native_group_take_error(struct kova_group *g) {
    g->failed->taken = true;
    const struct kova_native_task *r = (const void *)g->failed;
    return r->result;
}

#ifdef KOVA_TRACE
KOVA_RT uint32_t kova_error_trace_take(const struct kova_group *g) {
    const struct kova_native_task *r = (const void *)g->failed;
    const struct kova_error_trace *trace = (const void *)(r + 1);
    return kova_error_save(trace);
}
#endif

// Only reached on the verified success edge of the first wait. The kept
// list is immutable now, and its order is submission order, not run order.
KOVA_RT void kova_native_group_publish(struct kova_group *g) {
    for (struct kova_task *t = g->first; t != NULL; t = t->next) {
        struct kova_native_task *r = (void *)t;
        t->taken = true;
        void *context = r->payload + r->publish_offset;
        void *value = (unsigned char *)r->result + r->value_offset;
#ifdef KOVA_TRACE
        // Import before the typed publication copies the whole result.
        if (r->result_tag && *r->result_tag != 0)
            *r->result_tag = kova_error_save((const void *)(r + 1));
#endif
        r->publish(context, value, t->at);
    }
}

KOVA_RT void kova_native_group_close(struct kova_group *g) {
    kova_group_end(g);
    free(g);
}

// The mask is the entire shared state. Concurrent first calls may race to compute it;
// publish just one answer, including for a library entered before any Kova startup.
#if defined(__x86_64__) || (defined(__aarch64__) && !defined(KOVA_SYS_ARM_EXTENSIONS_ALWAYS))
static unsigned cpu_features(void) {
    static unsigned mask;
    unsigned seen = __atomic_load_n(&mask, __ATOMIC_RELAXED);
    if (!seen) {
        unsigned found = 0;
#if defined(__x86_64__)
        unsigned regs[4];
        kova_find_cpuid(1, regs);
        // Preserve only the leaf 1 ECX bits we use. Bit 29 here represents SHA
        // from leaf 7 EBX, not the unrelated F16C bit of leaf 1.
        found = regs[2] & ~(1u << 29);
        kova_find_cpuid(0, regs);
        if (regs[0] >= 7) {
            kova_find_cpuid(7, regs);
            found |= regs[1] & (1u << 29);
        }
#else
        found = kova_sys_arm_features();
#endif
        const char *baseline = getenv("KOVA_CPU_BASELINE");
        if (baseline && baseline[0] == '1' && !baseline[1]) found = 0;
        found |= 1; // initialized
        if (__atomic_compare_exchange_n(&mask, &seen, found, false, __ATOMIC_RELAXED, __ATOMIC_RELAXED))
            seen = found;
    }
    return seen;
}
#endif

KOVA_RT bool kova_native_has_popcnt(void) {
#if defined(__x86_64__)
    return (cpu_features() & (1u << 23)) != 0;
#else
    return false;
#endif
}

KOVA_RT bool kova_native_has_pclmul(void) {
#if defined(__x86_64__)
    return (cpu_features() & (1u << 1)) != 0;
#else
    return false;
#endif
}

KOVA_RT bool kova_native_has_sse42(void) {
#if defined(__x86_64__)
    return (cpu_features() & (1u << 20)) != 0;
#else
    return false;
#endif
}

KOVA_RT bool kova_native_has_ssse3(void) {
#if defined(__x86_64__)
    return (cpu_features() & (1u << 9)) != 0;
#else
    return false;
#endif
}

KOVA_RT bool kova_native_has_sha(void) {
#if defined(__x86_64__)
    return (cpu_features() & (1u << 29)) != 0;
#else
    return false;
#endif
}

KOVA_RT bool kova_native_has_sha2(void) {
#if defined(__aarch64__) && defined(KOVA_SYS_ARM_EXTENSIONS_ALWAYS)
    return true;
#elif defined(__aarch64__)
    return (cpu_features() & (1u << 6)) != 0;
#else
    return false;
#endif
}

KOVA_RT bool kova_native_has_aes(void) {
#if defined(__x86_64__)
    return (cpu_features() & (1u << 25)) != 0;
#else
    return false;
#endif
}

KOVA_RT bool kova_native_has_arm_aes(void) {
#if defined(__aarch64__) && defined(KOVA_SYS_ARM_EXTENSIONS_ALWAYS)
    return true;
#elif defined(__aarch64__)
    return (cpu_features() & (1u << 3)) != 0;
#else
    return false;
#endif
}

KOVA_RT bool kova_native_has_pmull(void) {
#if defined(__aarch64__) && defined(KOVA_SYS_ARM_EXTENSIONS_ALWAYS)
    return true;
#elif defined(__aarch64__)
    return (cpu_features() & (1u << 4)) != 0;
#else
    return false;
#endif
}

KOVA_RT bool kova_native_has_crc32(void) {
#if defined(__aarch64__) && defined(KOVA_SYS_ARM_EXTENSIONS_ALWAYS)
    return true;
#elif defined(__aarch64__)
    return (cpu_features() & (1u << 7)) != 0;
#else
    return false;
#endif
}

// The entries once more, as generated code calls them, by the compiler's table: C refuses a
// definition that differs. Kova's own builds and checks of the runtime give this; a user's has none.
#ifdef KOVA_ENTRIES
#include KOVA_ENTRIES
#endif
