// The runtime of a C library built from `KOVA_INTERNAL_LLVM_TARGET=wasm32` text: one thread,
// no `std::Io`, no tasks. It defines only what such a library may call; anything else a body
// reaches is an undefined symbol at the final link (`emcc` must keep that an error).
//
// Core keeps its 64-bit ABI on wasm32: `usize` is an i64 and a pointer in memory has an 8-byte
// slot. wasm checks each callee's exact signature, so after the C library's own headers
// `size_t` is a 64-bit name here, for the shared runtime headers and for every entry below.
// The C library still takes its own 32-bit sizes: an allocation is checked before it narrows.
#include <errno.h>
#include <fenv.h>
#include <float.h>
#include <langinfo.h>
#include <limits.h>
#include <malloc.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef size_t kova_c_size;
#undef SIZE_MAX
#define SIZE_MAX UINT64_MAX
#define size_t uint64_t

#define KOVA_RT __attribute__((visibility("default")))
#define KOVA_FN static inline __attribute__((unused))
#define KOVA_STATE __attribute__((unused)) static
#define KOVA_COLD __attribute__((noreturn, cold, noinline, unused)) static void
#define KOVA_RT_COLD __attribute__((noreturn, cold, noinline, unused)) KOVA_RT void
#define KOVA_LIBRARY 1

// `%zu` reads a C `size_t`; the shared headers pass it the 64-bit one.
__attribute__((format(printf, 3, 4), unused)) static int kova_wasm_snprintf(char *out, kova_c_size n, const char *format, ...) {
    char wide[256];
    kova_c_size at = 0;
    for (const char *p = format; *p != 0; p++) {
        if (at + 3 >= sizeof wide) abort();
        if (*p == 'z') {
            wide[at++] = 'l';
            wide[at++] = 'l';
        } else {
            wide[at++] = *p;
        }
    }
    wide[at] = 0;
    va_list args;
    va_start(args, format);
    const int written = vsnprintf(out, n, wide, args);
    va_end(args);
    return written;
}
#define snprintf kova_wasm_snprintf
// The checked formats say `%zu` for a 64-bit value, as above.
#pragma clang diagnostic ignored "-Wformat"

// One line on standard error, the browser's console.
struct kova_diag { bool failed; };
struct kova_part { const void *bytes; size_t len; };
KOVA_FN struct kova_part kova_diag_bytes(const void *p, size_t n) { return (struct kova_part){p, n}; }
KOVA_FN struct kova_part kova_diag_text(const char *s) { return kova_diag_bytes(s, strlen(s)); }
KOVA_FN void kova_diag_parts(const struct kova_part *parts, int n) {
    for (int i = 0; i < n; i++) fwrite(parts[i].bytes, 1, (kova_c_size)parts[i].len, stderr);
    fflush(stderr);
}
#define KOVA_DIAG_RECORD(d, ...) do { \
    (void)(d); \
    const struct kova_part kova_parts[] = {__VA_ARGS__}; \
    kova_diag_parts(kova_parts, sizeof kova_parts / sizeof *kova_parts); \
} while (0)
KOVA_FN void kova_diag_write(struct kova_diag *d, const void *bytes, size_t len) {
    KOVA_DIAG_RECORD(d, kova_diag_bytes(bytes, len));
}

KOVA_RT_COLD kova_panic(const char *reason, const char *at) {
    KOVA_DIAG_RECORD(NULL, kova_diag_text("panic: "), kova_diag_text(reason),
                     kova_diag_text(at != NULL ? " at " : ""), kova_diag_text(at != NULL ? at : ""),
                     kova_diag_text("\n"));
    abort();
}

// An allocation the C library can count: past its `size_t`, out of memory.
KOVA_FN void *kova_wasm_realloc(void *p, size_t n) {
    if (n > PTRDIFF_MAX) return NULL;
#ifdef KOVA_WASM_FILL
    // A test build: fresh memory holds garbage, so a read of a pointer slot's unwritten high
    // half shows.
    const kova_c_size old = p == NULL ? 0 : malloc_usable_size(p);
    p = realloc(p, n == 0 ? 1 : (kova_c_size)n);
    if (p != NULL && malloc_usable_size(p) > old) memset((char *)p + old, 0xAA, malloc_usable_size(p) - old);
    return p;
#else
    return realloc(p, n == 0 ? 1 : (kova_c_size)n);
#endif
}

KOVA_RT void *kova_alloc(size_t size, const char *at) {
    void *p = kova_wasm_realloc(NULL, size);
    if (p == NULL) kova_panic("out of memory", at);
    return p;
}

KOVA_RT void *kova_resize(void *p, size_t n, size_t size, const char *at) {
    void *q = size != 0 && n > SIZE_MAX / size ? NULL : kova_wasm_realloc(p, n * size);
    if (q == NULL) kova_panic("out of memory", at);
    return q;
}

KOVA_RT void *kova_walk_stack_resize(void *p, size_t n, size_t size, const char *at) {
    return kova_resize(p, n, size, at);
}

KOVA_RT void *kova_resize_aligned(void *p, size_t n, size_t stride, const char *at, size_t alignment) {
    p = kova_resize(p, n, stride, at);
    if (((uintptr_t)p & (alignment - 1)) == 0) return p;
    void *q;
    const kova_c_size bytes = n * stride == 0 ? 1 : (kova_c_size)(n * stride);
    if (posix_memalign(&q, (kova_c_size)alignment, bytes) != 0) kova_panic("out of memory", at);
    memcpy(q, p, bytes);
    free(p);
    return q;
}

KOVA_RT void kova_free_alloc(void *p) { free(p); }

KOVA_FN void kova_copy(void *to, const void *from, size_t n) {
    if (n != 0) memmove(to, from, (kova_c_size)n);
}

KOVA_RT_COLD kova_index_fail(size_t i, size_t len, const char *at) {
    char reason[96];
    snprintf(reason, sizeof reason, "index %zu is out of range for a length of %zu", i, len);
    kova_panic(reason, at);
}

KOVA_RT_COLD kova_copy_run_fail(size_t count, size_t n, const char *fix, const char *at) {
    char reason[512];
    snprintf(reason, sizeof reason, "a run of %zu item%s is given %zu: a copy needs a run of as many items as it copies, as `%s`", count, count == 1 ? "" : "s", n, fix);
    kova_panic(reason, at);
}

// The descriptors a body writes: the pointer is the low half of its slot.
typedef struct {
    const uint8_t *ptr;
    uint64_t len;
    uint64_t cap;
} kova_string;
_Static_assert(offsetof(kova_string, len) == 8 && sizeof(kova_string) == 24, "String descriptor ABI");
struct kova_native_bytes { const uint8_t *items; uint64_t count; };
#define KOVA_STRING(s, n) ((kova_string){(const uint8_t *)(s), (n), 0})

KOVA_STATE bool kova_testing;
#define KOVA_DEBUG_MARK '\x1e'

// The portable parts of the ordinary runtime. The byte search is arm64's: plain C vectors.
#include "../../lib/runtime/arch/arm64/find_byte.h"
#include "../../lib/runtime/core/find.h"
#include "../../lib/runtime/core/text.h"
#include "../../lib/runtime/core/bytes.h"
#include "../../lib/runtime/core/unicode_tables.h"
#include "../../lib/runtime/core/graphemes.h"
#include "../../lib/runtime/core/fmt.h"
#include "../../lib/runtime/core/floats.h"
#include "../../lib/runtime/core/simd.h"
_Static_assert(offsetof(struct kova_bytes, f_count) == 8 && sizeof(struct kova_bytes) == 32, "List descriptor ABI");

// No CPU slots to hand back around a call: there is one thread.
KOVA_RT bool kova_native_c_enter(void) { return false; }
KOVA_RT void kova_native_c_leave(bool reentry) { (void)reentry; }

KOVA_RT_COLD kova_native_slice_fail(size_t len, size_t start, size_t end, size_t flags, const char *at) {
    kova_slice_range(len, flags & 1, start, flags & 2, end, flags & 4, at);
    kova_panic("slice check failed on a range in bounds", at);
}

// Hashing: SplitMix64's mix of 8 bytes a step. The seed is fixed: a page has no secret to keep
// from its own keys, and the same input then gives the same run. A `Map`'s order never shows it.
#define KOVA_WASM_SEED UINT64_C(0x9e3779b97f4a7c15)
KOVA_FN uint64_t kova_wasm_mix(uint64_t z) {
    z = (z ^ (z >> 30)) * UINT64_C(0xbf58476d1ce4e5b9);
    z = (z ^ (z >> 27)) * UINT64_C(0x94d049bb133111eb);
    return z ^ (z >> 31);
}
KOVA_RT uint64_t kova_os_hash_seed(void) { return KOVA_WASM_SEED; }
KOVA_RT uint64_t kova_os_hash_bytes(const uint8_t *items, size_t count) {
    uint64_t h = KOVA_WASM_SEED ^ count;
    for (; count >= 8; items += 8, count -= 8) {
        uint64_t word;
        memcpy(&word, items, 8);
        h = kova_wasm_mix(h ^ word) + KOVA_WASM_SEED;
    }
    uint64_t last = 0;
    if (count != 0) memcpy(&last, items, (kova_c_size)count);
    return kova_wasm_mix(h ^ last);
}

KOVA_STATE uint32_t kova_next_id;
KOVA_RT uint32_t kova_os_next_id(const char *at) {
    (void)at;
    return kova_next_id++ * 2654435769u;
}

KOVA_RT size_t kova_os_find_byte(const uint8_t *items, size_t count, uint8_t b, const char *at) {
    (void)at;
    return kova_find_byte(items, count, b);
}
KOVA_RT size_t kova_os_find(const uint8_t *items, size_t count, const uint8_t *part, size_t n, const char *at) {
    (void)at;
    return kova_find(items, count, part, n);
}
KOVA_RT size_t kova_os_find_last(const uint8_t *items, size_t count, const uint8_t *part, size_t n, const char *at) {
    (void)at;
    if (count < n) return count;
    for (size_t i = count - n + 1; i > 0; i--)
        if (memcmp(items + i - 1, part, (kova_c_size)n) == 0) return i - 1;
    return count;
}

// The entries `lib/runtime/object.c` gives native code, over the same functions.
KOVA_RT float kova_native_rem_f32(float a, float b) { return __builtin_fmodf(a, b); }
KOVA_RT double kova_native_rem_f64(double a, double b) { return __builtin_fmod(a, b); }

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
KOVA_NATIVE_SUM(uint64_t, usize)
KOVA_NATIVE_SUM(int8_t, i8)
KOVA_NATIVE_SUM(int16_t, i16)
KOVA_NATIVE_SUM(int32_t, i32)
KOVA_NATIVE_SUM(int64_t, i64)
KOVA_NATIVE_SUM(int64_t, isize)

KOVA_RT double kova_native_parse_f64(const kova_string *s) { return kova_parse_f64(*s); }
KOVA_RT int kova_native_compare_bytes(const uint8_t *left, size_t left_len, const uint8_t *right, size_t right_len) {
    return kova_cmp_bytes(left, left_len, right, right_len);
}
KOVA_RT void kova_native_clone_string(kova_string *out, const kova_string *value, const char *at) {
    *out = kova_clone_string(*value, at);
}
KOVA_RT void kova_native_string_from_list(kova_string *out, const struct kova_bytes *in) {
    *out = kova_bytes_string(*in);
}
KOVA_RT void kova_native_read_string(kova_string *out, const void *p) {
    if (p == NULL) *out = (kova_string){0};
    else *out = kova_clone_string(KOVA_STRING(p, strlen(p)), "a string read from C");
}
KOVA_RT void kova_native_read_bytes(struct kova_bytes *out, const void *p, size_t n, const char *at) {
    *out = kova_read_bytes(p, n, at);
}
KOVA_RT void kova_native_copy_run(void *to, size_t count, const void *from, size_t n, size_t stride,
                                 const char *fix, const char *at) {
    if (count != n) kova_copy_run_fail(count, n, fix, at);
    kova_copy(to, from, n * stride);
}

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
TEXT_HELPER(void, pad_columns, (kova_string *o, size_t start, size_t width, int how, const char *fill, size_t n), (o, start, width, how, fill, n))

KOVA_RT void kova_native_lit_string_ref(kova_string *o, const kova_string *s) { kova_lit_string(o, *s); }
KOVA_RT void kova_native_append_hex_byte(kova_string *out, uint8_t byte) {
    char pair[2];
    kova_hex_byte(pair, byte);
    kova_text_put(out, pair, sizeof pair);
}
KOVA_RT void kova_native_fmt_pointer(kova_string *o, const void *p) { kova_fmt_radix(o, (uintptr_t)p, 16, 2); }
KOVA_RT void kova_native_fmt_columns_ref(kova_string *o, const kova_string *s, size_t n) { kova_fmt_columns(o, *s, n); }
KOVA_RT void kova_native_fmt_word_exp(kova_string *o, uint64_t word, bool signed_, int places, bool upper) {
    const bool negative = signed_ && (word >> 63) != 0;
    kova_fmt_exp_int(o, negative, negative ? 0 - word : word, places, upper);
}
KOVA_RT int kova_native_swap_lit_hex(int how) {
    const int saved = kova_lit_hex;
    kova_lit_hex = how;
    return saved;
}
KOVA_RT void kova_native_lit_int(kova_string *o, uint64_t v, unsigned bits, bool is_signed) {
    if (kova_lit_hex) kova_fmt_radix(o, v & (UINT64_MAX >> (64 - bits)), 16, kova_lit_hex & 3);
    else if (is_signed) kova_fmt_i64(o, (int64_t)v);
    else kova_fmt_u64(o, v);
}
