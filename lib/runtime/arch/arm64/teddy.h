// Teddy's scan, under `core/teddy.h`, as x86-64's (`arch/x86_64/teddy.h`), with NEON, which
// every arm64 has: which of up to 8 buckets of literals may start at each of 32 places at a
// time, two blocks of 16 a step, by a lookup of each byte's two halves (`tbl`). Written with the
// C compiler's vector types and `tbl` as assembly, not `<arm_neon.h>` (as `find_byte.h`). Needs
// `find_byte.h` before it; `core/teddy_test.c` compiles the three alone.
//
// `masks` holds 8 rows of 32 bytes: for each byte `k` (0 to 3) of a fingerprint, row `2k` by
// the byte's low 4 bits and row `2k + 1` by its high 4, each the bucket bits of the literals
// whose byte `k` has those bits; NEON reads the first half of each. A block with a candidate
// is compared with its literals inside the loop (`kova_teddy_block`, `core/teddy.h`), so a text
// with many candidates keeps the masks in registers. Every load is of bytes in the range, so a
// sanitized build uses it too.

#include <stddef.h>
#include <stdint.h>
#include <string.h>

struct kova_teddy;
static inline __attribute__((always_inline)) size_t kova_teddy_block(const struct kova_teddy *t, const uint8_t *items, size_t count, size_t i, uint32_t places, const uint8_t out[32]);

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

// A bit for each of the 32 places of `a` then `b` that has a bucket: each lane's bit of the
// 8 in its half picked, then each half's 8 bytes summed (their bits are apart) by a multiply.
static inline __attribute__((always_inline, unused)) uint32_t kova_teddy_places(kova_u8x16 a, kova_u8x16 b) {
    const kova_u8x16 bit = {1, 2, 4, 8, 16, 32, 64, 128, 1, 2, 4, 8, 16, 32, 64, 128};
    const kova_u8x16 x = (kova_u8x16)(a != 0) & bit, y = (kova_u8x16)(b != 0) & bit;
    uint64_t h[4];
    memcpy(h, &x, 16);
    memcpy(h + 2, &y, 16);
    uint32_t places = 0;
    for (size_t k = 0; k < 4; k++) places |= (uint32_t)((h[k] * 0x0101010101010101u) >> 56) << (8 * k);
    return places;
}

// `kova_teddy_scan` for a fingerprint of `m` bytes, a constant where it is inlined.
static inline __attribute__((always_inline, unused)) size_t kova_teddy_scan16(const struct kova_teddy *t, const uint8_t *masks, const size_t m, const uint8_t *items, size_t *at, size_t end, size_t count) {
    kova_u8x16 lo[4], hi[4];
    for (size_t k = 0; k < 4; k++) {
        lo[k] = kova_find_load(masks + 64 * k);
        hi[k] = kova_find_load(masks + 64 * k + 32);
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
        if (__builtin_expect(kova_find_lanes((kova_u8x16)((a | b) != 0)) != 0, 0)) {
            uint8_t out[32];
            memcpy(out, &a, 16);
            memcpy(out + 16, &b, 16);
            if ((found = kova_teddy_block(t, items, count, i, kova_teddy_places(a, b), out)) != SIZE_MAX) break;
        }
    }
    *at = i;
    return found;
}

// From `*at`, in steps of 32 places while the 32 and the `m - 1` bytes after them fit in `end`,
// the first place where one of `t`'s literals starts, whole within `count` (`kova_teddy_block`),
// a block's places tested first by the fingerprint's `m` bytes (1 to 4) by `masks`; else
// `SIZE_MAX`. `*at` is left at the block it was found in, or at the first block that didn't fit.
static __attribute__((noinline, unused)) size_t kova_teddy_scan(const struct kova_teddy *t, const uint8_t *masks, size_t m, const uint8_t *items, size_t *at, size_t end, size_t count) {
    if (m == 1) return kova_teddy_scan16(t, masks, 1, items, at, end, count);
    if (m == 2) return kova_teddy_scan16(t, masks, 2, items, at, end, count);
    if (m == 3) return kova_teddy_scan16(t, masks, 3, items, at, end, count);
    return kova_teddy_scan16(t, masks, 4, items, at, end, count);
}
