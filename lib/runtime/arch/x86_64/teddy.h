// Teddy's scan, under `core/teddy.h`: which of up to 8 buckets of literals may start at each of
// 32 places at a time, by a lookup of each byte's two halves (`pshufb`). SSSE3, two blocks of
// 16 places a step, or AVX2, one of 32, by the processor (`kova_find_cpu`, asked once a
// program); without SSSE3 there is no scan, and `kova_teddy_build` makes no search. Written with
// the C compiler's vector types and builtins, not `<immintrin.h>` (as `find_byte.h`). Needs
// `find_byte.h` before it; `core/teddy_test.c` compiles the three alone.
//
// `masks` holds 8 rows of 32 bytes: for each byte `k` (0 to 3) of a fingerprint, row `2k` by
// the byte's low 4 bits and row `2k + 1` by its high 4, each the bucket bits of the literals
// whose byte `k` has those bits; the two halves of a row are the same, for AVX2's lookup, which
// is within each half. A block with a candidate is compared with its literals inside the loop
// (`kova_teddy_block`, `core/teddy.h`), so a text with many candidates keeps the masks in
// registers. Every load is of bytes in the range, so a sanitized build uses it too.

#include <stddef.h>
#include <stdint.h>
#include <string.h>

typedef uint8_t kova_u8x16 __attribute__((vector_size(16)));
typedef char kova_i8x16 __attribute__((vector_size(16)));

struct kova_teddy;
static inline __attribute__((always_inline)) size_t kova_teddy_block(const struct kova_teddy *t, const uint8_t *items, size_t count, size_t i, uint32_t places, const uint8_t out[32]);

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
static inline __attribute__((always_inline, unused, target("ssse3"))) size_t kova_teddy_scan16(const struct kova_teddy *t, const uint8_t *masks, const size_t m, const uint8_t *items, size_t *at, size_t end, size_t count) {
    kova_u8x16 lo[4], hi[4];
    for (size_t k = 0; k < 4; k++) {
        memcpy(&lo[k], masks + 64 * k, 16);
        memcpy(&hi[k], masks + 64 * k + 32, 16);
    }
    size_t i = *at, found = SIZE_MAX;
    for (; i + 31 + m <= end; i += 32) {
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
        if (m > 3) {
            a &= kova_teddy_look16(lo[3], hi[3], p + 3);
            b &= kova_teddy_look16(lo[3], hi[3], p + 19);
        }
        if (__builtin_expect(__builtin_ia32_pmovmskb128((kova_i8x16)((a | b) == 0)) != 0xFFFF, 0)) {
            const uint32_t places = ~((uint32_t)__builtin_ia32_pmovmskb128((kova_i8x16)(a == 0)) |
                                      (uint32_t)__builtin_ia32_pmovmskb128((kova_i8x16)(b == 0)) << 16);
            uint8_t out[32];
            memcpy(out, &a, 16);
            memcpy(out + 16, &b, 16);
            if ((found = kova_teddy_block(t, items, count, i, places, out)) != SIZE_MAX) break;
        }
    }
    *at = i;
    return found;
}

static __attribute__((noinline, unused, target("ssse3"))) size_t kova_teddy_scan_ssse3(const struct kova_teddy *t, const uint8_t *masks, size_t m, const uint8_t *items, size_t *at, size_t end, size_t count) {
    if (m == 1) return kova_teddy_scan16(t, masks, 1, items, at, end, count);
    if (m == 2) return kova_teddy_scan16(t, masks, 2, items, at, end, count);
    if (m == 3) return kova_teddy_scan16(t, masks, 3, items, at, end, count);
    return kova_teddy_scan16(t, masks, 4, items, at, end, count);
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
static inline __attribute__((always_inline, unused, target("avx2"))) size_t kova_teddy_scan32(const struct kova_teddy *t, const uint8_t *masks, const size_t m, const uint8_t *items, size_t *at, size_t end, size_t count) {
    kova_u8x32 lo[4], hi[4];
    for (size_t k = 0; k < 4; k++) {
        memcpy(&lo[k], masks + 64 * k, 32);
        memcpy(&hi[k], masks + 64 * k + 32, 32);
    }
    size_t i = *at, found = SIZE_MAX;
    for (; i + 31 + m <= end; i += 32) {
        const uint8_t *p = items + i;
        kova_u8x32 a = kova_teddy_look32(lo[0], hi[0], p);
        if (m > 1) a &= kova_teddy_look32(lo[1], hi[1], p + 1);
        if (m > 2) a &= kova_teddy_look32(lo[2], hi[2], p + 2);
        if (m > 3) a &= kova_teddy_look32(lo[3], hi[3], p + 3);
        const uint32_t places = ~(uint32_t)__builtin_ia32_pmovmskb256((kova_i8x32)(a == 0));
        if (__builtin_expect(places != 0, 0)) {
            uint8_t out[32];
            memcpy(out, &a, 32);
            if ((found = kova_teddy_block(t, items, count, i, places, out)) != SIZE_MAX) break;
        }
    }
    *at = i;
    return found;
}

static __attribute__((noinline, unused, target("avx2"))) size_t kova_teddy_scan_avx2(const struct kova_teddy *t, const uint8_t *masks, size_t m, const uint8_t *items, size_t *at, size_t end, size_t count) {
    if (m == 1) return kova_teddy_scan32(t, masks, 1, items, at, end, count);
    if (m == 2) return kova_teddy_scan32(t, masks, 2, items, at, end, count);
    if (m == 3) return kova_teddy_scan32(t, masks, 3, items, at, end, count);
    return kova_teddy_scan32(t, masks, 4, items, at, end, count);
}

// From `*at`, in steps of 32 places while the 32 and the `m - 1` bytes after them fit in `end`,
// the first place where one of `t`'s literals starts, whole within `count` (`kova_teddy_block`),
// a block's places tested first by the fingerprint's `m` bytes (1 to 4) by `masks`; else
// `SIZE_MAX`. `*at` is left at the block it was found in, or at the first block that didn't fit.
// Only where `kova_teddy_runs`.
static inline __attribute__((unused)) size_t kova_teddy_scan(const struct kova_teddy *t, const uint8_t *masks, size_t m, const uint8_t *items, size_t *at, size_t end, size_t count) {
    if (kova_find_avx2()) return kova_teddy_scan_avx2(t, masks, m, items, at, end, count);
    return kova_teddy_scan_ssse3(t, masks, m, items, at, end, count);
}
