// Teddy's scan, under `core/teddy.h`, as x86-64's (`arch/x86_64/teddy.h`), with NEON, which
// every arm64 has: which of up to 8 buckets of literals may start at each of 32 places at a
// time, two blocks of 16 a step, by a lookup of each byte's two halves (`tbl`). Written with the
// C compiler's vector types and `tbl` as assembly, not `<arm_neon.h>` (as `find_byte.h`). Needs
// `find_byte.h` before it; `core/teddy_test.c` compiles the three alone.
//
// `masks` holds 6 rows of 32 bytes: for each byte `k` (0 to 2) of a fingerprint, row `2k` by
// the byte's low 4 bits and row `2k + 1` by its high 4, each the bucket bits of the literals
// whose byte `k` has those bits; NEON reads the first half of each. Every load is of bytes in
// the range, so a sanitized build uses it too.

#include <stddef.h>
#include <stdint.h>
#include <string.h>

// Whether this processor runs the scan.
static inline __attribute__((unused)) int kova_teddy_runs(void) {
    return 1;
}

// Each byte of `index` (0 to 15) looked up in the 16 bytes of `table`.
static inline __attribute__((always_inline, unused)) kova_u8x16 kova_teddy_tbl(kova_u8x16 table, kova_u8x16 index) {
    kova_u8x16 r;
    __asm__("tbl %0.16b, {%1.16b}, %2.16b" : "=w"(r) : "w"(table), "w"(index));
    return r;
}

// The buckets of the 16 places from `p` by the fingerprint's byte that `lo` and `hi` describe.
static inline __attribute__((always_inline, unused)) kova_u8x16 kova_teddy_look16(kova_u8x16 lo, kova_u8x16 hi, const uint8_t *p) {
    const kova_u8x16 v = kova_find_load(p);
    return kova_teddy_tbl(lo, v & 15) & kova_teddy_tbl(hi, v >> 4);
}

// `kova_teddy_scan` for a fingerprint of `m` bytes, a constant where it is inlined.
static inline __attribute__((always_inline, unused)) size_t kova_teddy_scan16(const uint8_t *masks, const size_t m, const uint8_t *items, size_t i, size_t count, uint8_t out[32]) {
    kova_u8x16 lo[3], hi[3];
    for (size_t k = 0; k < 3; k++) {
        lo[k] = kova_find_load(masks + 64 * k);
        hi[k] = kova_find_load(masks + 64 * k + 32);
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
        if (kova_find_lanes((kova_u8x16)((a | b) != 0)) != 0) {
            memcpy(out, &a, 16);
            memcpy(out + 16, &b, 16);
            return i;
        }
    }
    return i;
}

// From `i`, in steps of 32 places, the first `i` where one of the 32 places from it has, for
// each of the fingerprint's `m` bytes (1 to 3) from there, a bucket in common, with each
// place's buckets in `out`; or the first `i` where the 32 places and the `m - 1` bytes after
// them don't fit in `count`.
static __attribute__((noinline, unused)) size_t kova_teddy_scan(const uint8_t *masks, size_t m, const uint8_t *items, size_t i, size_t count, uint8_t out[32]) {
    if (m == 1) return kova_teddy_scan16(masks, 1, items, i, count, out);
    if (m == 2) return kova_teddy_scan16(masks, 2, items, i, count, out);
    return kova_teddy_scan16(masks, 3, items, i, count, out);
}
