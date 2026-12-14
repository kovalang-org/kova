// The x86-64 blocks of `core/compare.h`'s byte comparison, with SSE2, which every x86-64 has:
// 16 bytes a compare, 64 a test in the long loop. Unaligned loads of bytes the caller has.

#include <emmintrin.h>
#include <stdint.h>

// The bits a byte takes in `kova_compare_16`'s mask.
#define KOVA_COMPARE_LANE_BITS 1

static inline __attribute__((unused, always_inline)) __m128i kova_compare_eq(const uint8_t *a, const uint8_t *b) {
    return _mm_cmpeq_epi8(_mm_loadu_si128((const __m128i *)a), _mm_loadu_si128((const __m128i *)b));
}

// 0 when the 16 bytes at `a` and `b` are equal; else a mask whose lowest set bit, over
// `KOVA_COMPARE_LANE_BITS`, is the index of the first byte that differs.
static inline __attribute__((unused, always_inline)) uint64_t kova_compare_16(const uint8_t *a, const uint8_t *b) {
    return (unsigned)_mm_movemask_epi8(kova_compare_eq(a, b)) ^ 0xffffu;
}

// Whether the 64 bytes at `a` and `b` differ.
static inline __attribute__((unused, always_inline)) int kova_compare_64(const uint8_t *a, const uint8_t *b) {
    const __m128i lo = _mm_and_si128(kova_compare_eq(a, b), kova_compare_eq(a + 16, b + 16));
    const __m128i hi = _mm_and_si128(kova_compare_eq(a + 32, b + 32), kova_compare_eq(a + 48, b + 48));
    return _mm_movemask_epi8(_mm_and_si128(lo, hi)) != 0xffff;
}
