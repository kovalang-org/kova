// Runtime entry points shared by native code.
#define KOVA_RT __attribute__((visibility("default")))
#define KOVA_RT_INLINE KOVA_RT
#define KOVA_RT_STATE KOVA_RT
#define KOVA_RT_COLD __attribute__((noreturn, cold, noinline, unused)) KOVA_RT void
#define KOVA_RUNTIME_HEAPS 1
#include "prelude.h"
#include "core/aligned_heap.h"
#ifdef KOVA_TRACE
#include "core/trace.h"
#endif
#include "core/checked_heap_roots.h"
#include "os/posix/testdata.h"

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
// The end hook is a no-op if the system-cc runtime was built without checking.
KOVA_RT int kova_native_status(int rc) {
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
        struct kova_diag d = {0};
        KOVA_DIAG_RECORD(&d, kova_diag_text("an error left the test through the `try` at "),
                         kova_diag_text(kova_test_error.at), kova_diag_text(": "),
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
    const int err = kova_testdata_load(world, testdata, at);
    if (err == 0) return world;
    fprintf(stderr, "could not load test data at `%s`: %s\n", testdata, kova_failure_text(kova_os_failure(err)));
    kova_os_sim_drop(world, at);
    return NULL;
}

KOVA_RT bool kova_native_sim_body(void (*entry)(struct kova_native_world), uint64_t seed, const char *testdata) {
    void *world = kova_native_test_world(seed, testdata);
    if (world == NULL) return false;
    entry((struct kova_native_world){{world, NULL}});
    kova_os_sim_drop(world, "the end of the test");
    return true;
}

static void kova_native_test_begin(int argc, char **argv, bool checked_heap, uint64_t seed) {
    kova_testing = true;
    if (argc > 3 && argv[3][0]) kova_panic_path = argv[3];
    if (checked_heap) kova_start_checked();
    else kova_start();
    kova_start_test_hash(seed);
}

// A test image, written or system-linked, carries every requested root; argv[1] selects
// one by its index, argv[2] is the test's seed. Each root has exactly one of the two entry forms.
struct kova_native_test_root {
    void (*plain)(void);
    void (*simulated)(struct kova_native_world);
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
    KOVA_RT T kova_core_slice_sum_##N(const T *items, size_t count, const char *at) { \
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

KOVA_RT double kova_native_parse_f64(const kova_string *s, const char *at) { return kova_parse_f64(*s, at); }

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
KOVA_RT int kova_native_compare_string(const kova_string *left, const kova_string *right) {
    return kova_cmp_string(*left, *right);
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

// Concrete cold/library operations that native code calls. Their
// ordinary C callers still get the inline versions from the prelude.
#define TEXT_HELPER(ret, name, params, args) \
    KOVA_RT ret kova_native_##name params { return kova_##name args; }
TEXT_HELPER(void, text_put, (kova_string *o, const void *p, size_t n), (o, p, n))
TEXT_HELPER(void, fmt_bool, (kova_string *o, bool v), (o, v))
TEXT_HELPER(void, fmt_f64, (kova_string *o, double v), (o, v))
TEXT_HELPER(void, fmt_i64, (kova_string *o, int64_t v), (o, v))
TEXT_HELPER(void, fmt_u64, (kova_string *o, uint64_t v), (o, v))
TEXT_HELPER(int, places, (size_t p, const char *at), (p, at))
TEXT_HELPER(void, fmt_fixed, (kova_string *o, double v, int n), (o, v, n))
TEXT_HELPER(void, fmt_radix, (kova_string *o, uint64_t v, unsigned base, int how), (o, v, base, how))
TEXT_HELPER(void, fmt_float, (kova_string *o, double v, bool single, bool omit), (o, v, single, omit))
TEXT_HELPER(void, fmt_exp, (kova_string *o, double v, bool single, int places, bool upper), (o, v, single, places, upper))
TEXT_HELPER(void, pretty, (kova_string *o, size_t start), (o, start))
TEXT_HELPER(void, plus, (kova_string *o, size_t start), (o, start))
TEXT_HELPER(void, pad_zeros, (kova_string *o, size_t start, size_t width, size_t prefix), (o, start, width, prefix))
TEXT_HELPER(void, pad, (kova_string *o, size_t start, size_t width, int how, const char *fill, size_t n), (o, start, width, how, fill, n))
#undef TEXT_HELPER

KOVA_RT void kova_native_lit_string_ref(kova_string *o, const kova_string *s) {
    kova_lit_string(o, *s);
}

KOVA_RT void kova_native_debug_ref(const kova_string *s) {
    kova_debug_print(*s);
}

KOVA_RT void kova_native_append_hex_byte(kova_string *out, uint8_t byte) {
    char pair[2];
    kova_hex_byte(pair, byte);
    kova_text_put(out, pair, sizeof pair);
}

KOVA_RT void kova_native_fmt_pointer(kova_string *o, const void *p) {
    kova_fmt_radix(o, (uintptr_t)p, 16, 2);
}

KOVA_RT void kova_native_fmt_chars_ref(kova_string *o, const kova_string *s, size_t n) {
    kova_fmt_chars(o, *s, n);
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
    } else if (is_signed) {
        kova_fmt_i64(o, (int64_t)v);
    } else {
        kova_fmt_u64(o, v);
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

// std::os's ordinary Kova ABI supplies borrowed strings and mutable slices
// by address. The runtime's primitives take a string value or items/count.
struct kova_native_mut_bytes { uint8_t *items; uint64_t count; };
struct kova_native_bytes { const uint8_t *items; uint64_t count; };
struct kova_native_strings { const kova_string *items; uint64_t count; };

KOVA_RT void kova_native_os_sim_set_env(void *world, const kova_string *name, const kova_string *value, const char *at) {
    kova_os_sim_set_env(world, *name, *value, at);
}
// Core borrows the input descriptor by address and supplies owned output homes.
KOVA_RT void kova_core_sim_set_stdin(void *world, const struct kova_native_bytes *bytes, const char *at) {
    kova_os_sim_set_stdin(world, bytes->items, bytes->count, at);
}
KOVA_RT void kova_core_sim_printed(kova_string *out, void *world, int32_t stream, const char *at) {
    *out = kova_os_sim_printed(world, stream, at);
}
KOVA_RT void kova_core_sim_cwd(kova_string *out, void *world, const char *at) {
    *out = kova_os_sim_cwd(world, at);
}
KOVA_RT void kova_native_os_fill_entropy(void *world, const struct kova_native_mut_bytes *bytes, const char *at) {
    kova_os_fill_entropy(world, bytes->items, bytes->count, at);
}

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

// Decode exactly one byte-aligned field. Check the count before touching the run.
KOVA_RT uint64_t kova_core_endian_read(const uint8_t *p, size_t n, size_t width, bool big, const char *at) {
    if (n != width) kova_endian_length(width, n, at);
    uint64_t bits = 0;
    for (size_t i = 0; i < width; ++i) bits = (bits << 8) | p[big ? i : width - 1 - i];
    return bits;
}

KOVA_RT void kova_core_endian_write(uint8_t *p, uint64_t bits, size_t width, bool big) {
    for (size_t i = 0; i < width; ++i, bits >>= 8) p[big ? width - 1 - i : i] = (uint8_t)bits;
}

// Keep the task-free OS bridges at the descriptor boundary: the Kova
// implementations still map errors, manage owners and choose the operation.
#define OS_BRIDGE(ret, name, params, args) \
    KOVA_RT ret kova_native_os_##name params { return kova_os_##name args; }
OS_BRIDGE(int64_t, read, (void *world, void *stop, int32_t *fd, const struct kova_native_mut_bytes *b, const char *at),
          (world, stop, fd, b->items, b->count, at))
OS_BRIDGE(uint8_t, read_exact_at, (void *world, void *stop, int32_t fd, uint64_t off, const struct kova_native_mut_bytes *b, const char *at),
          (world, stop, fd, off, b->items, b->count, at))
OS_BRIDGE(int64_t, tty_read, (void *world, void *stop, int32_t *fd, const struct kova_native_mut_bytes *b, const char *at),
          (world, stop, fd, b->items, b->count, at))
OS_BRIDGE(int32_t, open, (const kova_string *p, uint8_t how, uint32_t mode, const char *at), (*p, how, mode, at))
OS_BRIDGE(bool, has_env, (const kova_string *p, const char *at), (*p, at))
OS_BRIDGE(bool, sim_has_env, (void *world, const kova_string *name, const char *at), (world, *name, at))
// Core supplies the result home explicitly. It is uninitialized, unlike a
// mut String argument, so install the owned value without dropping it first.
KOVA_RT void kova_native_os_env_into(kova_string *out, const kova_string *name, const char *at) {
    *out = kova_os_env(*name, at);
}
KOVA_RT void kova_native_os_sim_env_into(kova_string *out, void *world, const kova_string *name, const char *at) {
    *out = kova_os_sim_env(world, *name, at);
}
OS_BRIDGE(uint8_t, mkdir, (const kova_string *p, uint32_t mode, const char *at), (*p, mode, at))
#define PATH_BRIDGE(name) OS_BRIDGE(uint8_t, name, (const kova_string *p, const char *at), (*p, at))
PATH_BRIDGE(remove)
PATH_BRIDGE(remove_tree)
#undef PATH_BRIDGE
#define PATH_OUT_BRIDGE(name) OS_BRIDGE(uint8_t, name, (const kova_string *p, kova_string *out, const char *at), (*p, out, at))
PATH_OUT_BRIDGE(realpath)
PATH_OUT_BRIDGE(readdir)
PATH_OUT_BRIDGE(readlink)
#undef PATH_OUT_BRIDGE
#define TWO_PATH_BRIDGE(name) OS_BRIDGE(uint8_t, name, (const kova_string *a, const kova_string *b, const char *at), (*a, *b, at))
TWO_PATH_BRIDGE(rename)
TWO_PATH_BRIDGE(symlink)
#undef TWO_PATH_BRIDGE
OS_BRIDGE(uint8_t, stat, (const kova_string *p, bool follow, uint8_t *kind, uint64_t *size, uint32_t *mode, int64_t *seconds, uint32_t *nanos, const char *at),
          (*p, follow, kind, size, mode, seconds, nanos, at))
OS_BRIDGE(uint8_t, same_file, (const kova_string *a, const kova_string *b, bool *out, const char *at), (*a, *b, out, at))
OS_BRIDGE(uint8_t, chmod, (const kova_string *p, uint32_t mode, const char *at), (*p, mode, at))
OS_BRIDGE(uint8_t, set_mtime, (const kova_string *p, int64_t seconds, uint32_t nanos, const char *at), (*p, seconds, nanos, at))
OS_BRIDGE(int32_t, draft_open, (const kova_string *p, bool private_file, uint32_t mode, int32_t *dir, kova_string *name, kova_string *temp, const char *at),
          (*p, private_file, mode, dir, name, temp, at))
OS_BRIDGE(uint8_t, draft_finish, (int32_t fd, int32_t dir, const kova_string *name, bool private_file, uint32_t mode, kova_string *temp, const char *at),
          (fd, dir, *name, private_file, mode, temp, at))
OS_BRIDGE(void, draft_drop, (void *world, int32_t fd, int32_t dir, const kova_string *temp, const char *at),
          (world, fd, dir, *temp, at))
OS_BRIDGE(int32_t, sim_draft_open, (void *world, const kova_string *p, bool private_file, uint32_t mode, int32_t *dir, kova_string *name, const char *at),
          (world, *p, private_file, mode, dir, name, at))
OS_BRIDGE(uint8_t, sim_draft_finish, (void *world, int32_t fd, int32_t dir, const kova_string *name, bool private_file, const char *at),
          (world, fd, dir, *name, private_file, at))
OS_BRIDGE(uint8_t, walk_open, (void *world, void *stop, const kova_string *root, void **out, const char *at),
          (world, stop, *root, out, at))

// Both real and simulated locks use the shared runtime's wait and error handling.
OS_BRIDGE(uint8_t, file_lock, (void *world, void *stop, const kova_string *path, uint32_t mode, int32_t *out, const char *at),
          (world, stop, *path, mode, out, at))

// Simulated counterparts of the real file and stream bridges. Keep the
// world's turn and stop handling in the same runtime entry points as C.
OS_BRIDGE(int32_t, sim_open, (void *world, const kova_string *p, uint8_t how, uint32_t mode, const char *at), (world, *p, how, mode, at))
OS_BRIDGE(uint8_t, sim_chmod, (void *world, const kova_string *p, uint32_t mode, const char *at), (world, *p, mode, at))
OS_BRIDGE(uint8_t, sim_set_mtime, (void *world, const kova_string *p, int64_t seconds, uint32_t nanos, const char *at),
          (world, *p, seconds, nanos, at))
OS_BRIDGE(uint8_t, sim_stat, (void *world, const kova_string *p, bool follow, uint8_t *kind, uint64_t *size, uint32_t *mode, int64_t *seconds, uint32_t *nanos, const char *at),
          (world, *p, follow, kind, size, mode, seconds, nanos, at))
OS_BRIDGE(uint8_t, sim_mkdir, (void *world, const kova_string *p, uint32_t mode, const char *at), (world, *p, mode, at))
#define SIM_PATH_BRIDGE(name) OS_BRIDGE(uint8_t, sim_##name, (void *world, const kova_string *p, const char *at), (world, *p, at))
SIM_PATH_BRIDGE(remove)
SIM_PATH_BRIDGE(remove_tree)
#undef SIM_PATH_BRIDGE
#define SIM_PATH_OUT_BRIDGE(name) \
    OS_BRIDGE(uint8_t, sim_##name, (void *world, const kova_string *p, kova_string *out, const char *at), (world, *p, out, at))
SIM_PATH_OUT_BRIDGE(realpath)
SIM_PATH_OUT_BRIDGE(readdir)
SIM_PATH_OUT_BRIDGE(readlink)
#undef SIM_PATH_OUT_BRIDGE
#define SIM_TWO_PATH_BRIDGE(name) \
    OS_BRIDGE(uint8_t, sim_##name, (void *world, const kova_string *a, const kova_string *b, const char *at), (world, *a, *b, at))
SIM_TWO_PATH_BRIDGE(rename)
SIM_TWO_PATH_BRIDGE(symlink)
#undef SIM_TWO_PATH_BRIDGE
OS_BRIDGE(uint8_t, sim_same_file, (void *world, const kova_string *a, const kova_string *b, bool *out, const char *at),
          (world, *a, *b, out, at))

// Network operations share the C runtime's socket state. Translate only the
// native call's descriptors, leaving output addresses and caller site intact.
OS_BRIDGE(uint8_t, net_listen, (void *world, void *stop, const kova_string *address, void **out, const char *at),
          (world, stop, *address, out, at))
OS_BRIDGE(uint8_t, net_connect, (void *world, void *stop, const kova_string *address, void **out, const char *at),
          (world, stop, *address, out, at))
OS_BRIDGE(int64_t, net_read, (void *world, void *stop, void *socket, const struct kova_native_mut_bytes *b, const char *at),
          (world, stop, socket, b->items, b->count, at))
OS_BRIDGE(bool, net_redirect_address, (const kova_string *address, const char *at), (*address, at))

OS_BRIDGE(uint8_t, sim_set_program, (void *world, const kova_string *path, struct SimProgram *program, kova_sim_runner runner, const char *at),
          (world, *path, program, runner, at))

// Core passes descriptor operands by address; the C primitive takes items and count.
#define REF_BRIDGE(ret, name, params, args) \
    KOVA_RT ret kova_native_os_##name##_ref params { return kova_os_##name args; }
REF_BRIDGE(void *, process_start, (void *world, const kova_string *program,
    const struct kova_native_strings *args, const struct kova_native_strings *steps,
    const struct kova_native_strings *values, bool has_cwd, const kova_string *cwd,
    bool own_group, uint8_t stdin_kind, int32_t stdin_fd, const struct kova_native_bytes *bytes,
    int32_t stdout_fd, int32_t stderr_fd, uint8_t *failure, const char *at),
    (world, *program, args->items, args->count, steps->items, steps->count, values->items, values->count,
     has_cwd, *cwd, own_group, stdin_kind, stdin_fd, bytes->items, bytes->count, stdout_fd, stderr_fd, failure, at))
REF_BRIDGE(uint8_t, process_find, (void *world, const kova_string *name, const struct kova_native_strings *steps,
    const struct kova_native_strings *values, kova_string *out, const char *at),
    (world, *name, steps->items, steps->count, values->items, values->count, out, at))
REF_BRIDGE(uint8_t, file_write, (void *stop, int32_t *fd, const struct kova_native_bytes *b, const char *at),
    (stop, *fd, b->items, b->count, at))
REF_BRIDGE(uint8_t, write_at, (void *world, void *stop, int32_t *fd, uint64_t off, const struct kova_native_bytes *b, const char *at),
    (world, stop, fd, off, b->items, b->count, at))
REF_BRIDGE(uint8_t, tty_write, (void *stop, int32_t fd, const struct kova_native_bytes *b, const char *at),
    (stop, fd, b->items, b->count, at))
REF_BRIDGE(uint8_t, net_write, (void *world, void *stop, void *socket, const struct kova_native_bytes *b, const char *at),
    (world, stop, socket, b->items, b->count, at))
REF_BRIDGE(uint8_t, net_write_counted, (void *world, void *stop, void *socket, const struct kova_native_bytes *b, size_t *sent, const char *at),
    (world, stop, socket, b->items, b->count, sent, at))
REF_BRIDGE(uint8_t, net_write_unanswered, (void *world, void *stop, void *socket, const struct kova_native_bytes *b, size_t *sent, const char *at),
    (world, stop, socket, b->items, b->count, sent, at))
#undef REF_BRIDGE
#undef OS_BRIDGE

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
_Static_assert(sizeof(struct kova_native_hold) == 32 &&
               _Alignof(struct kova_native_hold) == 8, "native lock storage ABI");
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
KOVA_STATE _Thread_local struct kova_cpu_slots *kova_foreign_cpu;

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
#ifdef KOVA_INTERNAL_IO_EPOLL
    if (kova_io_c_active()) {
        kova_io_c_call(run, args, at != NULL ? at : kova_caller);
        return true;
    }
#else
    (void)run;
    (void)args;
    (void)at;
#endif
    return false;
}

// A core entry takes its caller's site after its inputs. The pool thread
// starts it with the wrapper's site, as a direct call would.
struct kova_core_blocking {
    void (*run)(void *, const char *);
    void *record;
    const char *at;
};

static void kova_core_blocking_run(void *data) {
    const struct kova_core_blocking *b = data;
    b->run(b->record, b->at);
}

KOVA_RT bool kova_core_blocking_call(void (*run)(void *, const char *), void *record, const char *at) {
    struct kova_core_blocking b = {.run = run, .record = record, .at = at};
    return kova_native_blocking_call(kova_core_blocking_run, &b, at);
}

// Native task storage stays opaque to the compiler. The payload is the
// target's ordinary closure-context layout and contains no runtime header.
typedef bool (*kova_native_run)(void *, void *, const char *);
typedef void (*kova_native_publish)(void *, void *, const char *);
typedef void (*kova_native_result_drop)(void *, const char *);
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
#ifdef KOVA_INTERNAL_IO_EPOLL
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

KOVA_RT void *kova_native_task_prepare(struct kova_group *g, const void *captures,
                                      size_t size, const size_t *caps, size_t n,
                                      const char *at, size_t result_size,
                                      size_t error_tag, size_t alignment
#ifdef KOVA_TRACE
                                      , size_t tag_offset_plus_one
#endif
                                      ) {
    // Captures and result share one allocation with the runtime header. Their
    // base and offsets must both honour the strictest checked carrier.
    if (alignment < 16) alignment = 16;
    size_t header = sizeof(struct kova_native_task);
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
#ifdef KOVA_INTERNAL_IO_EPOLL
    _Static_assert(sizeof(struct kova_io_site) == 16 && _Alignof(struct kova_io_site) == 8,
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
