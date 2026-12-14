// The arm64 blocks of `core/compare.h`'s byte comparison, with NEON, which every arm64 has: 16
// bytes a compare, 64 a test in the long loop. Unaligned loads of bytes the caller has. Written
// with the C compiler's vector types, as `arch/arm64/find_byte.h`; a compare's lanes narrowed by
// 4 bits (`shrn`) give 4 bits a byte in 64.

#include <stdint.h>
#include <string.h>

typedef uint8_t kova_compare_u8x16 __attribute__((vector_size(16)));
typedef uint16_t kova_compare_u16x8 __attribute__((vector_size(16)));
typedef uint8_t kova_compare_u8x8 __attribute__((vector_size(8)));

// The bits a byte takes in `kova_compare_16`'s mask.
#define KOVA_COMPARE_LANE_BITS 4

static inline __attribute__((unused, always_inline)) kova_compare_u8x16 kova_compare_eq(const uint8_t *a, const uint8_t *b) {
    kova_compare_u8x16 x, y;
    memcpy(&x, a, 16);
    memcpy(&y, b, 16);
    return (kova_compare_u8x16)(x == y);
}

// 4 bits for each of a compare's 16 lanes, all set where the bytes are equal.
static inline __attribute__((unused, always_inline)) uint64_t kova_compare_lanes(kova_compare_u8x16 eq) {
    const kova_compare_u8x8 narrow = __builtin_convertvector((kova_compare_u16x8)eq >> 4, kova_compare_u8x8);
    uint64_t lanes;
    memcpy(&lanes, &narrow, 8);
    return lanes;
}

// 0 when the 16 bytes at `a` and `b` are equal; else a mask whose lowest set bit, over
// `KOVA_COMPARE_LANE_BITS`, is the index of the first byte that differs.
static inline __attribute__((unused, always_inline)) uint64_t kova_compare_16(const uint8_t *a, const uint8_t *b) {
    return ~kova_compare_lanes(kova_compare_eq(a, b));
}

// Whether the 64 bytes at `a` and `b` differ.
static inline __attribute__((unused, always_inline)) int kova_compare_64(const uint8_t *a, const uint8_t *b) {
    const kova_compare_u8x16 lo = kova_compare_eq(a, b) & kova_compare_eq(a + 16, b + 16);
    const kova_compare_u8x16 hi = kova_compare_eq(a + 32, b + 32) & kova_compare_eq(a + 48, b + 48);
    return kova_compare_lanes(lo & hi) != UINT64_MAX;
}
