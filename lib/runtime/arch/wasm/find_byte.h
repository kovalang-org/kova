// The WebAssembly parts of the runtime's byte search, as arm64's (`arch/arm64/find_byte.h`, which says
// what each is for), with the 128-bit vectors that every browser since 2023 has (Safari 16.4 was the
// last): `i8x16.bitmask` gathers a compare's lanes into one bit each. Written with the C compiler's
// vector types. Self-contained: `core/find_test.c` compiles it with `core/find.h` alone.
//
// Every load of the byte search holds at least one byte of the range, and is an aligned 16-byte block
// or 16 bytes in one 4 KiB page, so none passes the end of the memory, whose size is a multiple of
// 64 KiB.

#include <stddef.h>
#include <stdint.h>
#include <string.h>

typedef uint8_t kova_u8x16 __attribute__((vector_size(16)));

// The 16 bytes at `p`, aligned or not.
static inline __attribute__((unused)) kova_u8x16 kova_find_load(const uint8_t *p) {
    kova_u8x16 v;
    memcpy(&v, p, 16);
    return v;
}

// Each of the 16 bytes at `p` compared with `b`: all ones where equal, else 0.
static inline __attribute__((unused)) kova_u8x16 kova_find_eq(const uint8_t *p, uint8_t b) {
    return (kova_u8x16)(kova_find_load(p) == (kova_u8x16){0} + b);
}

// A bit for each of a compare's 16 lanes.
static inline __attribute__((unused)) uint32_t kova_find_lanes(kova_u8x16 eq) {
    typedef signed char lanes __attribute__((vector_size(16)));
    return (uint32_t)__builtin_wasm_bitmask_i8x16((lanes)eq);
}

#define KOVA_FIND_LANE_BITS 1
typedef struct {
    kova_u8x16 b0, b1, b2;
} kova_find_set;
static inline __attribute__((unused)) kova_find_set kova_find_set_of(uint8_t b0, uint8_t b1, uint8_t b2) {
    return (kova_find_set){(kova_u8x16){0} + b0, (kova_u8x16){0} + b1, (kova_u8x16){0} + b2};
}
typedef kova_u8x16 kova_find_eqs;
// The compare of the block at `at` with the first `n` bytes, `n` a constant where inlined; of 4,
// with the first two and every byte below 0x20.
static inline __attribute__((unused, always_inline)) kova_find_eqs kova_find_set_eq(const uint8_t *at, kova_find_set w, int n) {
    const kova_u8x16 x = kova_find_load(at);
    kova_u8x16 eq = (kova_u8x16)(x == w.b0);
    if (n > 1) eq |= (kova_u8x16)(x == w.b1);
    if (n == 3) eq |= (kova_u8x16)(x == w.b2);
    if (n == 4) eq |= (kova_u8x16)(x < 0x20);
    return eq;
}
static inline __attribute__((unused, always_inline)) kova_find_eqs kova_find_set_eq_any(const uint8_t *at, kova_find_set w, int n) {
    return kova_find_set_eq(at, w, n);
}
static inline __attribute__((unused, always_inline)) kova_find_eqs kova_find_eqs_or(kova_find_eqs a, kova_find_eqs b) {
    return a | b;
}
static inline __attribute__((unused, always_inline)) uint64_t kova_find_eqs_mask(kova_find_eqs eq) {
    return kova_find_lanes(eq);
}

// For the substring search: bit `j` is set when `at[o1 + j]` is `b1` and `at[o2 + j]` is `b2`.
#define KOVA_FIND_PAIR_SHIFT 0
static inline __attribute__((unused)) uint64_t kova_find_pair(const uint8_t *at, size_t o1, size_t o2, uint8_t b1, uint8_t b2) {
    return kova_find_lanes(kova_find_eq(at + o1, b1) & kova_find_eq(at + o2, b2));
}

// Whether a branch stays one is the engine's choice.
#define KOVA_FIND_KEEP_BRANCH() ((void)0)

// For the substring search: from `i`, in steps of 64, the first `i` where one of the 64 starts from
// `i` has `b1` at `o1` and `b2` at `o2`, or the first past `end - 48` where none does.
static __attribute__((noinline, unused)) size_t kova_find_scan(const uint8_t *items, size_t i, size_t end, size_t o1, size_t o2, uint8_t b1, uint8_t b2) {
    const uint8_t *p = items + o1, *q = items + o2;
    for (; i + 48 <= end; i += 64) {
        const kova_u8x16 m = (kova_find_eq(p + i, b1) & kova_find_eq(q + i, b2)) |
                             (kova_find_eq(p + i + 16, b1) & kova_find_eq(q + i + 16, b2)) |
                             (kova_find_eq(p + i + 32, b1) & kova_find_eq(q + i + 32, b2)) |
                             (kova_find_eq(p + i + 48, b1) & kova_find_eq(q + i + 48, b2));
        if (kova_find_lanes(m) != 0) break;
    }
    return i;
}
