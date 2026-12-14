// `memcmp` and `bcmp` for a written static program (`object.c`), which take them from the
// bundle's `libcompiler_rt.a` otherwise: Zig's are byte loops, and every long equality goes
// there, string `==`, a match on a long literal and `bytes_equal`, and the runtime's and `std`'s
// C. Here the processor's blocks (`arch/<processor>/compare.h`) compare 64 bytes a test in the
// long loop, 16 after it, the last 16 overlapping the block before; under 16 bytes, two words
// that overlap. Each load reads only bytes of the two ranges. Self-contained:
// `core/compare_test.c` compiles it with the processor's file alone.

#include <stddef.h>
#include <stdint.h>
#include <string.h>

static inline __attribute__((unused, always_inline)) uint64_t kova_compare_be64(const uint8_t *p) {
    uint64_t x;
    memcpy(&x, p, 8);
    return __builtin_bswap64(x);
}

static inline __attribute__((unused, always_inline)) uint64_t kova_compare_be32(const uint8_t *p) {
    uint32_t x;
    memcpy(&x, p, 4);
    return __builtin_bswap32(x);
}

static inline __attribute__((unused, always_inline)) int kova_compare_words(uint64_t x, uint64_t y) {
    return x == y ? 0 : x < y ? -1 : 1;
}

// The order of the `n` bytes at `a` and `b`: below 0, 0 or above 0 as `memcmp`'s. Where not
// `ordered`, only whether they differ, as `bcmp`'s.
static inline __attribute__((unused, always_inline)) int kova_compare(const uint8_t *a, const uint8_t *b, size_t n, int ordered) {
    if (n < 16) {
        // Read big-endian, two words compare as their bytes: the first 8 then the last 8 (the
        // bytes they share are equal by then), or the first 4 and the last 4 as one word.
        if (n >= 8) {
            const int first = kova_compare_words(kova_compare_be64(a), kova_compare_be64(b));
            return first != 0 ? first : kova_compare_words(kova_compare_be64(a + n - 8), kova_compare_be64(b + n - 8));
        }
        if (n >= 4)
            return kova_compare_words(kova_compare_be32(a) << 32 | kova_compare_be32(a + n - 4),
                                      kova_compare_be32(b) << 32 | kova_compare_be32(b + n - 4));
        if (n == 0) return 0;
        return (a[0] << 16 | a[n / 2] << 8 | a[n - 1]) - (b[0] << 16 | b[n / 2] << 8 | b[n - 1]);
    }
    size_t i = 0;
    for (; n - i > 64; i += 64) {
        if (kova_compare_64(a + i, b + i)) {
            if (!ordered) return 1;
            break;
        }
    }
    uint64_t differ = 0;
    for (; n - i > 16 && differ == 0; i += 16) differ = kova_compare_16(a + i, b + i);
    if (differ == 0) {
        i = n;
        differ = kova_compare_16(a + n - 16, b + n - 16);
        if (differ == 0) return 0;
    }
    if (!ordered) return 1;
    const size_t at = i - 16 + (size_t)__builtin_ctzll(differ) / KOVA_COMPARE_LANE_BITS;
    return a[at] - b[at];
}
