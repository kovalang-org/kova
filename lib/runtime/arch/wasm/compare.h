// The WebAssembly blocks of `core/compare.h`'s byte comparison, with 128-bit vectors: 16 bytes a
// compare, 64 a test in the long loop, `i8x16.bitmask` for a compare's lanes, one bit each.

#include <stdint.h>
#include <string.h>

typedef uint8_t kova_compare_u8x16 __attribute__((vector_size(16)));

// The bits a byte takes in `kova_compare_16`'s mask.
#define KOVA_COMPARE_LANE_BITS 1

static inline __attribute__((unused, always_inline)) kova_compare_u8x16 kova_compare_eq(const uint8_t *a, const uint8_t *b) {
    kova_compare_u8x16 x, y;
    memcpy(&x, a, 16);
    memcpy(&y, b, 16);
    return (kova_compare_u8x16)(x == y);
}

static inline __attribute__((unused, always_inline)) uint32_t kova_compare_lanes(kova_compare_u8x16 eq) {
    typedef signed char lanes __attribute__((vector_size(16)));
    return (uint32_t)__builtin_wasm_bitmask_i8x16((lanes)eq);
}

// 0 when the 16 bytes at `a` and `b` are equal; else a mask whose lowest set bit is the index of the
// first byte that differs.
static inline __attribute__((unused, always_inline)) uint64_t kova_compare_16(const uint8_t *a, const uint8_t *b) {
    return kova_compare_lanes(kova_compare_eq(a, b)) ^ 0xffffu;
}

// Whether the 64 bytes at `a` and `b` differ.
static inline __attribute__((unused, always_inline)) int kova_compare_64(const uint8_t *a, const uint8_t *b) {
    const kova_compare_u8x16 lo = kova_compare_eq(a, b) & kova_compare_eq(a + 16, b + 16);
    const kova_compare_u8x16 hi = kova_compare_eq(a + 32, b + 32) & kova_compare_eq(a + 48, b + 48);
    return kova_compare_lanes(lo & hi) != 0xffffu;
}
