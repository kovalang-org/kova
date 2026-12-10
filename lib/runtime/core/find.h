// The runtime's substring search, under `os::find` of two bytes or more (`core.h`), so under
// `String.contains`, `index_of`, `split`, `replace` and a regex that is one literal. It is the
// "generic SIMD" search of Rust's `memchr::memmem` and of Wojciech Muła's SIMD-friendly
// substring search: two of the part's bytes that are rare in text, at offsets `o1` and `o2`,
// are compared with 64 starts' bytes at once (`kova_find_scan`, the processor's: AVX2 where
// the processor has it, else SSE2, on x86-64; NEON on arm64), then a block of 64 where both
// match 16 starts at a time (`kova_find_pair`), and only a start where both match is compared
// with the whole part. Every load is of bytes in the range; the last block of 16 starts ends
// at the last start and overlaps the one before, whose starts it masks off.
//
// A part whose rare bytes are common in the text makes the search verify starts that don't
// match, a constant cost each but for the bytes that match before the first that doesn't;
// once those pass a quarter of the bytes it has passed (plus 256), the rest of the range goes
// to Crochemore and Perrin's two-way search, linear in the range, so the whole search is
// linear. Not the C library's `memmem`, which differs by target: the one a written static
// program links (Zig's libc's Boyer-Moore-Horspool) is quadratic. Fewer than 16 starts, a
// part of one byte (`kova_find_byte`), or a processor with no `kova_find_pair` take a loop
// or the two-way search. Needs `kova_find_byte`, `kova_find_pair` and `kova_find_scan`
// (`arch/<processor>/find_byte.h`) before it; `find_test.c` compiles the two alone.

#include <stddef.h>
#include <stdint.h>
#include <string.h>

// How common each byte is, 0 the rarest to 255 the most common: an ASCII byte by its count
// in English prose and in Kova, Zig and C source (a space most, then `e`, `t`, `a`, `s`, `n`;
// control bytes least), a byte past 0x7f by its place in UTF-8 text, where each script's lead
// bytes are as common as a capital letter and the 64 continuation bytes rarer.
static const uint8_t kova_find_rank[256] = {
    47, 0, 1, 2, 3, 4, 5, 6, 7, 8, 237, 9, 10, 11, 12, 13,
    14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29,
    255, 196, 222, 191, 122, 54, 137, 212, 234, 233, 221, 130, 238, 219, 243, 220,
    215, 209, 203, 198, 199, 133, 195, 127, 201, 126, 229, 223, 139, 226, 204, 138,
    129, 214, 140, 210, 141, 208, 200, 136, 123, 202, 121, 124, 190, 135, 188, 197,
    192, 46, 193, 205, 211, 128, 125, 131, 120, 53, 55, 207, 134, 206, 45, 218,
    241, 252, 228, 244, 245, 254, 235, 231, 242, 247, 132, 225, 246, 236, 250, 248,
    239, 189, 249, 251, 253, 240, 227, 230, 224, 232, 194, 217, 213, 216, 43, 30,
    56, 57, 58, 59, 60, 61, 62, 63, 64, 65, 66, 67, 68, 69, 70, 71,
    72, 73, 74, 75, 76, 77, 78, 79, 80, 81, 82, 83, 84, 85, 86, 87,
    88, 89, 90, 91, 92, 93, 94, 95, 96, 97, 98, 99, 100, 101, 102, 103,
    104, 105, 106, 107, 108, 109, 110, 111, 112, 113, 114, 115, 116, 117, 118, 119,
    31, 32, 142, 143, 144, 145, 146, 147, 148, 149, 150, 151, 152, 153, 154, 155,
    156, 157, 158, 159, 160, 161, 162, 163, 164, 165, 166, 167, 168, 169, 170, 171,
    172, 173, 174, 175, 176, 177, 178, 179, 180, 181, 182, 183, 184, 185, 186, 187,
    48, 49, 50, 51, 52, 33, 34, 35, 36, 37, 38, 39, 40, 41, 42, 44,
};

// How many of the `n` bytes at `a` and at `b` are the same before the first that differs.
static inline __attribute__((unused)) size_t kova_find_same(const uint8_t *a, const uint8_t *b, size_t n) {
    size_t k = 0;
    for (; n - k >= 8; k += 8) {
        uint64_t x, y;
        memcpy(&x, a + k, 8);
        memcpy(&y, b + k, 8);
        if (x != y) break;
    }
    while (k < n && a[k] == b[k]) k++;
    return k;
}

// Where the greatest suffix of the `n` bytes at `part`, by byte order (`flip` 0) or its
// reverse (1), starts, less one (`SIZE_MAX` for the whole part); its period in `*period`.
static inline __attribute__((unused)) size_t kova_find_max_suffix(const uint8_t *part, size_t n, int flip, size_t *period) {
    size_t ms = SIZE_MAX, j = 0, k = 1, p = 1;
    while (j + k < n) {
        const uint8_t a = part[j + k], b = part[ms + k];
        if (a == b) {
            if (k == p) {
                j += p;
                k = 1;
            } else {
                k++;
            }
        } else if (flip ? a > b : a < b) {
            j += k;
            k = 1;
            p = j - ms;
        } else {
            ms = j++;
            k = p = 1;
        }
    }
    *period = p;
    return ms;
}

// The two-way search (Crochemore and Perrin, 1991): where the first match of the `n` bytes at
// `part`, one or more, starts in the `count` at `items`, or `count` when there is none, in
// about 2 * `count` byte compares at most. The part is cut at a critical place `c`; each start
// compares the right side left to right, a mismatch moving past what matched, then the left
// side. A start whose last byte is in no place of the part moves `n` at once.
static inline __attribute__((unused)) size_t kova_find_two_way(const uint8_t *items, size_t count, const uint8_t *part, size_t n) {
    if (count < n) return count;
    uint64_t in_part[4] = {0, 0, 0, 0};
    for (size_t k = 0; k < n; k++) in_part[part[k] >> 6] |= (uint64_t)1 << (part[k] & 63);
    size_t p, p2;
    const size_t s1 = kova_find_max_suffix(part, n, 0, &p), s2 = kova_find_max_suffix(part, n, 1, &p2);
    const size_t c = (s2 + 1 > s1 + 1 ? s2 : s1) + 1;
    if (s2 + 1 > s1 + 1) p = p2;
    const size_t last = count - n;
    // A part of period `p`: after the right side matched, the `n - p` bytes a move of `p`
    // keeps are known to match and aren't compared again (`known`).
    const int periodic = memcmp(part, part + p, c) == 0;
    const size_t move = periodic ? p : (c > n - c ? c : n - c) + 1;
    size_t j = 0, known = 0;
    while (j <= last) {
        const uint8_t end = items[j + n - 1];
        if ((in_part[end >> 6] >> (end & 63) & 1) == 0) {
            j += n;
            known = 0;
            continue;
        }
        size_t i = c > known ? c : known;
        while (i < n && part[i] == items[j + i]) i++;
        if (i < n) {
            j += i - c + 1;
            known = 0;
            continue;
        }
        for (i = c; i > known && part[i - 1] == items[j + i - 1];) i--;
        if (i <= known) return j;
        j += move;
        known = periodic ? n - p : 0;
    }
    return count;
}

#ifdef KOVA_FIND_PAIR_SHIFT
// The first of the starts `mask` marks among the 16 from `i` (`kova_find_pair`'s) where the
// `n` bytes at `part` match, or `SIZE_MAX` when there is none; adds the bytes that matched at the
// others to `*work`.
static inline __attribute__((unused)) size_t kova_find_verify(const uint8_t *items, size_t i, uint64_t mask, const uint8_t *part, size_t n, size_t *work) {
    for (; mask != 0; mask &= mask - 1) {
        const size_t at = i + ((size_t)__builtin_ctzll(mask) >> KOVA_FIND_PAIR_SHIFT);
        const size_t same = kova_find_same(items + at, part, n);
        if (same == n) return at;
        *work += same;
    }
    return SIZE_MAX;
}
#endif

// Where the first match of the `n` bytes at `part` starts in the `count` at `items`, or
// `count` when there is none. An empty part matches at 0; `items` may be NULL when `count` is 0.
static inline __attribute__((unused)) size_t kova_find(const uint8_t *items, size_t count, const uint8_t *part, size_t n) {
    if (n == 0) return 0;
    if (count < n) return count;
    if (n == 1) return kova_find_byte(items, count, part[0]);
    const size_t last = count - n;
    if (last < 15) {
        // Fewer than 16 starts: its first and last byte, then the whole part.
        for (size_t i = 0; i <= last; i++)
            if (items[i] == part[0] && items[i + n - 1] == part[n - 1] && kova_find_same(items + i, part, n) == n)
                return i;
        return count;
    }
#ifdef KOVA_FIND_PAIR_SHIFT
    // The rarest byte, then the rarest at another offset.
    size_t o1 = 0, o2 = 1;
    for (size_t k = 1; k < n; k++)
        if (kova_find_rank[part[k]] < kova_find_rank[part[o1]]) o1 = k;
    if (o1 == 1) o2 = 0;
    for (size_t k = 0; k < n; k++)
        if (k != o1 && kova_find_rank[part[k]] < kova_find_rank[part[o2]]) o2 = k;
    const uint8_t b1 = part[o1], b2 = part[o2];
    // Blocks of 64 starts while all 64 come before the last block of 16, whose first start is
    // `end`: the scan skips those with no candidate, the four blocks of 16 of one that has are
    // verified; then a block of 16 at a time, the last masked to the starts not yet compared.
    const size_t end = last - 15;
    size_t i = 0, work = 0, found;
    for (;;) {
        i = kova_find_scan(items, i, end, o1, o2, b1, b2);
        if (i + 48 > end) break;
        if ((found = kova_find_verify(items, i, kova_find_pair(items + i, o1, o2, b1, b2), part, n, &work)) != SIZE_MAX ||
            (found = kova_find_verify(items, i + 16, kova_find_pair(items + i + 16, o1, o2, b1, b2), part, n, &work)) != SIZE_MAX ||
            (found = kova_find_verify(items, i + 32, kova_find_pair(items + i + 32, o1, o2, b1, b2), part, n, &work)) != SIZE_MAX ||
            (found = kova_find_verify(items, i + 48, kova_find_pair(items + i + 48, o1, o2, b1, b2), part, n, &work)) != SIZE_MAX)
            return found;
        if (work > 256 + i / 4) return i + 64 + kova_find_two_way(items + i + 64, count - i - 64, part, n);
        i += 64;
    }
    for (; i <= last; i += 16) {
        uint64_t keep = ~(uint64_t)0;
        if (i > end) {
            keep <<= (i - end) << KOVA_FIND_PAIR_SHIFT;
            i = end;
        }
        found = kova_find_verify(items, i, kova_find_pair(items + i, o1, o2, b1, b2) & keep, part, n, &work);
        if (found != SIZE_MAX) return found;
    }
    return count;
#else
    return kova_find_two_way(items, count, part, n);
#endif
}
