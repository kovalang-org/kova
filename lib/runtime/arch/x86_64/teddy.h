// Teddy's scan, under `core/teddy.h`: which of up to 8 buckets of literals may start at each of
// 32 places at a time, by a lookup of each byte's two halves (`pshufb`). SSSE3, two blocks of
// 16 places a step, or AVX2, one of 32, by the processor (`kova_find_cpu`, asked once a
// program); without SSSE3 there is no scan, and `kova_teddy_build` makes no search. Written with
// the C compiler's vector types and builtins, not `<immintrin.h>` (as `find_byte.h`). Needs
// `find_byte.h` before it; `core/teddy_test.c` compiles the three alone.
//
// `masks` holds 6 rows of 32 bytes: for each byte `k` (0 to 2) of a fingerprint, row `2k` by
// the byte's low 4 bits and row `2k + 1` by its high 4, each the bucket bits of the literals
// whose byte `k` has those bits; the two halves of a row are the same, for AVX2's lookup, which
// is within each half. Every load is of bytes in the range, so a sanitized build uses it too.

#include <stddef.h>
#include <stdint.h>
#include <string.h>

typedef uint8_t kova_u8x16 __attribute__((vector_size(16)));
typedef char kova_i8x16 __attribute__((vector_size(16)));

// Whether this processor runs the scan.
static inline __attribute__((unused)) int kova_teddy_runs(void) {
    return (kova_find_cpu() & KOVA_CPU_SSSE3) != 0;
}

// The buckets of the 16 places from `p` by the fingerprint's byte that `lo` and `hi` describe.
static inline __attribute__((always_inline, unused, target("ssse3"))) kova_u8x16 kova_teddy_look16(kova_u8x16 lo, kova_u8x16 hi, const uint8_t *p) {
    kova_u8x16 v;
    memcpy(&v, p, 16);
    const kova_u8x16 low = v & 15, high = v >> 4;
    return (kova_u8x16)__builtin_ia32_pshufb128((kova_i8x16)lo, (kova_i8x16)low) &
           (kova_u8x16)__builtin_ia32_pshufb128((kova_i8x16)hi, (kova_i8x16)high);
}

// `kova_teddy_scan` with SSSE3 for a fingerprint of `m` bytes, a constant where it is inlined.
static inline __attribute__((always_inline, unused, target("ssse3"))) size_t kova_teddy_scan16(const uint8_t *masks, const size_t m, const uint8_t *items, size_t i, size_t count, uint8_t out[32]) {
    kova_u8x16 lo[3], hi[3];
    for (size_t k = 0; k < 3; k++) {
        memcpy(&lo[k], masks + 64 * k, 16);
        memcpy(&hi[k], masks + 64 * k + 32, 16);
    }
    for (; i + 31 + m <= count; i += 32) {
        const uint8_t *p = items + i;
        kova_u8x16 a = kova_teddy_look16(lo[0], hi[0], p), b = kova_teddy_look16(lo[0], hi[0], p + 16);
        if (m > 1) {
            a &= kova_teddy_look16(lo[1], hi[1], p + 1);
            b &= kova_teddy_look16(lo[1], hi[1], p + 17);
        }
        if (m > 2) {
            a &= kova_teddy_look16(lo[2], hi[2], p + 2);
            b &= kova_teddy_look16(lo[2], hi[2], p + 18);
        }
        if (__builtin_ia32_pmovmskb128((kova_i8x16)((a | b) == 0)) != 0xFFFF) {
            memcpy(out, &a, 16);
            memcpy(out + 16, &b, 16);
            return i;
        }
    }
    return i;
}

static __attribute__((noinline, unused, target("ssse3"))) size_t kova_teddy_scan_ssse3(const uint8_t *masks, size_t m, const uint8_t *items, size_t i, size_t count, uint8_t out[32]) {
    if (m == 1) return kova_teddy_scan16(masks, 1, items, i, count, out);
    if (m == 2) return kova_teddy_scan16(masks, 2, items, i, count, out);
    return kova_teddy_scan16(masks, 3, items, i, count, out);
}

// As `kova_teddy_look16`, for 32 places.
static inline __attribute__((always_inline, unused, target("avx2"))) kova_u8x32 kova_teddy_look32(kova_u8x32 lo, kova_u8x32 hi, const uint8_t *p) {
    kova_u8x32 v;
    memcpy(&v, p, 32);
    const kova_u8x32 low = v & 15, high = v >> 4;
    return (kova_u8x32)__builtin_ia32_pshufb256((kova_i8x32)lo, (kova_i8x32)low) &
           (kova_u8x32)__builtin_ia32_pshufb256((kova_i8x32)hi, (kova_i8x32)high);
}

// `kova_teddy_scan` with AVX2, as `kova_teddy_scan16`.
static inline __attribute__((always_inline, unused, target("avx2"))) size_t kova_teddy_scan32(const uint8_t *masks, const size_t m, const uint8_t *items, size_t i, size_t count, uint8_t out[32]) {
    kova_u8x32 lo[3], hi[3];
    for (size_t k = 0; k < 3; k++) {
        memcpy(&lo[k], masks + 64 * k, 32);
        memcpy(&hi[k], masks + 64 * k + 32, 32);
    }
    for (; i + 31 + m <= count; i += 32) {
        const uint8_t *p = items + i;
        kova_u8x32 a = kova_teddy_look32(lo[0], hi[0], p);
        if (m > 1) a &= kova_teddy_look32(lo[1], hi[1], p + 1);
        if (m > 2) a &= kova_teddy_look32(lo[2], hi[2], p + 2);
        if (__builtin_ia32_pmovmskb256((kova_i8x32)(a == 0)) != -1) {
            memcpy(out, &a, 32);
            return i;
        }
    }
    return i;
}

static __attribute__((noinline, unused, target("avx2"))) size_t kova_teddy_scan_avx2(const uint8_t *masks, size_t m, const uint8_t *items, size_t i, size_t count, uint8_t out[32]) {
    if (m == 1) return kova_teddy_scan32(masks, 1, items, i, count, out);
    if (m == 2) return kova_teddy_scan32(masks, 2, items, i, count, out);
    return kova_teddy_scan32(masks, 3, items, i, count, out);
}

// From `i`, in steps of 32 places, the first `i` where one of the 32 places from it has, for
// each of the fingerprint's `m` bytes (1 to 3) from there, a bucket in common, with each
// place's buckets in `out`; or the first `i` where the 32 places and the `m - 1` bytes after
// them don't fit in `count`. Only where `kova_teddy_runs`.
static inline __attribute__((unused)) size_t kova_teddy_scan(const uint8_t *masks, size_t m, const uint8_t *items, size_t i, size_t count, uint8_t out[32]) {
    if (kova_find_avx2()) return kova_teddy_scan_avx2(masks, m, items, i, count, out);
    return kova_teddy_scan_ssse3(masks, m, items, i, count, out);
}
