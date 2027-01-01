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
// program links (Zig's libc's Boyer-Moore-Horspool) is quadratic. A part of
// one byte takes `kova_find_byte`; a processor with no `kova_find_pair`, a loop or the two-way
// search.
//
// Most texts are short (a URL, a name), and there the way in costs more than the search: ranking
// the part's bytes takes a cycle or more each, and a branch on the length is mispredicted text after
// text. So up to 64 starts are searched by the part's first and last byte, with blocks that
// overlap in place of a loop, and the part's bytes are ranked from `KOVA_FIND_RANK_FROM` starts.
//
// Needs `kova_find_pair` and `kova_find_scan`, and the byte search's blocks
// (`arch/<processor>/find_byte.h`), before it; `find_test.c` compiles the two alone.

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
// Nothing where the processor's header doesn't define it (only `arch/arm64/find_byte.h`
// does): on x86-64 both compilers branch on the hint alone, and Clang there, given the same
// statement, stops unrolling the loop, 5 to 8% slower a call.
#ifndef KOVA_FIND_KEEP_BRANCH
#define KOVA_FIND_KEEP_BRANCH() ((void)0)
#endif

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

static inline __attribute__((unused)) size_t kova_find_byte(const uint8_t *items, size_t count, uint8_t b);

#ifdef KOVA_FIND_PAIR_SHIFT
// A range of this many starts or more is searched by the part's two rarest bytes, a shorter one
// by its first and last: ranking the part's bytes costs more than it saves there.
#define KOVA_FIND_RANK_FROM 512

// `kova_find` for more than 64 starts. Apart from it, so that its short searches need no stack frame.
static __attribute__((noinline, unused)) size_t kova_find_long(const uint8_t *items, size_t count, const uint8_t *part, size_t n) {
    const size_t last = count - n;
    // The rarest byte and the next rarest, at another offset, in one pass. A rarer byte turns up
    // only a few times in a part, and a caller searches for one part again and again, so an update
    // is marked unlikely: a branch the processor predicts. As a select (`cmov`, `csel`) each byte
    // would wait for the loads of the one before, most of the cost of a call whose match is 64
    // bytes on. Clang for Apple's processors and both compilers for x86-64 heed the hint; for
    // generic arm64 (Linux's runtime) Clang and GCC still select, so there
    // `KOVA_FIND_KEEP_BRANCH` keeps each update a branch.
    size_t o1 = 0, o2 = n - 1;
    if (last + 1 >= KOVA_FIND_RANK_FROM) {
        uint8_t r1 = kova_find_rank[part[0]], r2 = kova_find_rank[part[o2]];
        for (size_t k = 1; k + 1 < n; k++) {
            const uint8_t r = kova_find_rank[part[k]];
            if (__builtin_expect(r < r1 || r < r2, 0)) {
                KOVA_FIND_KEEP_BRANCH();
                // In place of the more common of the two.
                if (r1 > r2) {
                    o1 = k;
                    r1 = r;
                } else {
                    o2 = k;
                    r2 = r;
                }
            }
        }
    }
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
}

// Which of the 16 bytes at `at` are `b`, as `kova_find_pair` marks them.
static inline __attribute__((unused, always_inline)) uint64_t kova_find_one(const uint8_t *at, uint8_t b) {
    return kova_find_pair(at, 0, 0, b, b);
}

// The first of the starts below 16 that `mask` marks where the part matches, or `count`. This and
// `kova_find_near` are apart from `kova_find_short`, which so needs no stack frame: in most texts
// no start has both bytes.
static __attribute__((noinline, unused)) size_t kova_find_marked(const uint8_t *items, size_t count, const uint8_t *part, size_t n, uint64_t mask) {
    size_t work = 0;
    const size_t found = kova_find_verify(items, 0, mask, part, n, &work);
    return found == SIZE_MAX ? count : found;
}

// `kova_find` for 16 to 64 starts where one has the part's first and last byte.
static __attribute__((noinline, unused)) size_t kova_find_near(const uint8_t *items, size_t count, const uint8_t *part, size_t n) {
    const size_t end = count - n - 15;
    size_t work = 0;
    for (size_t i = 0;; i = end - i < 16 ? end : i + 16) {
        // A start in two blocks is compared again only where it didn't match.
        const size_t found = kova_find_verify(items, i, kova_find_pair(items + i, 0, n - 1, part[0], part[n - 1]), part, n, &work);
        if (found != SIZE_MAX) return found;
        if (i == end) return count;
    }
}

// `kova_find` for 1 to 15 starts, by the part's first and last byte. Every load is inside the
// range: of 16 bytes or more, its first 16 and its last 16; of fewer, two words that overlap.
static inline __attribute__((unused, always_inline)) size_t kova_find_few(const uint8_t *items, size_t count, const uint8_t *part, size_t n) {
    enum { S = KOVA_FIND_PAIR_SHIFT };
    const size_t last = count - n;
    uint64_t mask;
    if (count >= 16) {
        // The start `last` has its last byte in the last of the 16 lanes.
        mask = kova_find_one(items, part[0]) & (kova_find_one(items + count - 16, part[n - 1]) >> ((15 - last) << S));
    } else {
        uint64_t w[2] = {0, 0};
        if (count >= 8) {
            memcpy(&w[0], items, 8);
            memcpy(&w[1], items + count - 8, 8);
            // Two shifts: 16 - `count` is 8 when `count` is 8.
            w[1] = w[1] >> (8 * (15 - count)) >> 8;
        } else if (count >= 4) {
            uint32_t lo, hi;
            memcpy(&lo, items, 4);
            memcpy(&hi, items + count - 4, 4);
            w[0] = lo | (uint64_t)hi << (8 * (count - 4));
        } else {
            w[0] = items[0] | (uint64_t)items[1] << 8 | (uint64_t)items[count - 1] << (8 * (count - 1));
        }
        const uint8_t *at = (const uint8_t *)w;
        mask = kova_find_one(at, part[0]) & (kova_find_one(at, part[n - 1]) >> ((n - 1) << S));
        mask &= ((uint64_t)1 << ((last + 1) << S)) - 1;
    }
    return mask == 0 ? count : kova_find_marked(items, count, part, n, mask);
}
#endif

// For 2 to 16 bytes, testing both ends leaves few starts to compare, and even if every
// start passes, work per start is bounded. Each block has 16 complete candidate windows.
static inline __attribute__((unused)) size_t kova_find_last_short(const uint8_t *items, size_t count, const uint8_t *part, size_t n) {
    size_t left = count - n + 1;
#ifdef KOVA_FIND_PAIR_SHIFT
    while (left >= 16) {
        left -= 16;
        uint64_t mask = kova_find_pair(items + left, 0, n - 1, part[0], part[n - 1]);
        while (mask != 0) {
            const unsigned bit = 63 - __builtin_clzll(mask);
            const size_t i = left + (bit >> KOVA_FIND_PAIR_SHIFT);
            if (memcmp(items + i, part, n) == 0) return i;
            mask ^= (uint64_t)1 << bit;
        }
    }
#endif
    while (left != 0) {
        const size_t i = --left;
        if (items[i] == part[0] && items[i + n - 1] == part[n - 1] && memcmp(items + i, part, n) == 0)
            return i;
    }
    return count;
}

// `kova_find` for a part of two bytes or more, no longer than the range. Inlined into its callers,
// as the runtime is built without tail calls: most of a short search's cost is the way in.
static inline __attribute__((unused, always_inline)) size_t kova_find_short(const uint8_t *items, size_t count, const uint8_t *part, size_t n) {
    const size_t last = count - n;
#ifndef KOVA_FIND_PAIR_SHIFT
    if (last < 15) {
        // Fewer than 16 starts: its first and last byte, then the whole part.
        for (size_t i = 0; i <= last; i++)
            if (items[i] == part[0] && items[i + n - 1] == part[n - 1] && kova_find_same(items + i, part, n) == n)
                return i;
        return count;
    }
    return kova_find_two_way(items, count, part, n);
#else
    if (last < 15) return kova_find_few(items, count, part, n);
    if (last >= 64) return kova_find_long(items, count, part, n);
    // 16 to 64 starts, by the first and last byte: always four blocks of 16, which overlap where
    // there are fewer than 64, so that how many there are decides no branch.
    const size_t end = last - 15, o = n - 1;
    const size_t i1 = end < 16 ? end : 16, i2 = end - i1;
    const uint8_t b1 = part[0], b2 = part[o];
    const uint64_t m0 = kova_find_pair(items, 0, o, b1, b2), m1 = kova_find_pair(items + i1, 0, o, b1, b2);
    const uint64_t m2 = kova_find_pair(items + i2, 0, o, b1, b2), m3 = kova_find_pair(items + end, 0, o, b1, b2);
    return (m0 | m1 | m2 | m3) == 0 ? count : kova_find_near(items, count, part, n);
#endif
}

// Where the first match of the `n` bytes at `part` starts in the `count` at `items`, or
// `count` when there is none. An empty part matches at 0; `items` may be NULL when `count` is 0.
static inline __attribute__((unused, always_inline)) size_t kova_find(const uint8_t *items, size_t count, const uint8_t *part, size_t n) {
    if (n < 2) return n == 0 ? 0 : kova_find_byte(items, count, part[0]);
    return count < n ? count : kova_find_short(items, count, part, n);
}

// The search for one byte (`kova_find_byte`), and for any of three, the low three of `set` (one
// of them repeated for two, all three the same for one), under `os::regex_skip` and
// `os::regex_skip_back`: the stretches a regex's DFA would step through in a state that every
// character but those bytes leads back to. Every load holds a byte of the range and is an aligned
// block of 16 bytes (32 in `kova_find_any_wide_run`), or a forward search's first 16 bytes where
// they are in one page; its bytes outside the range are masked off
// (`arch/<processor>/find_byte.h` says why); a sanitized build, or a processor with no
// `kova_find_set_eq`, takes the C library's `memchr` or a loop.
static inline __attribute__((unused)) int kova_find_in_set(uint8_t x, uint32_t set) {
    return x == (uint8_t)set || x == (uint8_t)(set >> 8) || x == (uint8_t)(set >> 16);
}

// `kova_find_byte`, `kova_find_any` and `kova_find_last_any` for `n` different bytes, 1 to 3:
// those of `set`'s low three, its first `n`, `n` a constant where inlined. Each of the three is
// one of them (a byte repeated, never a filler): the search that asks the processor first
// searches again by `set` alone (`kova_find_any_ask`). Forward, `n` may also be 4, the set of
// `kova_find_control`, 16 bytes at a time throughout.
#ifdef KOVA_FIND_LANE_BITS
// A bit for each of the 16 bytes of the aligned block at `at` (`KOVA_FIND_LANE_BITS` a byte),
// set where it is one of `w`'s first `n`.
static inline __attribute__((unused, always_inline)) uint64_t kova_find_set16(const uint8_t *at, kova_find_set w, int n) {
    return kova_find_eqs_mask(kova_find_set_eq(at, w, n));
}

#ifdef KOVA_FIND_WIDE
// The rest of a long range from `from` on (`kova_find_any_n`) or before `end`
// (`kova_find_last_any_n`) where the processor is not asked yet: asked, then searched again.
static inline __attribute__((unused)) size_t kova_find_any(const uint8_t *items, size_t count, uint32_t set);
static inline __attribute__((unused)) size_t kova_find_last_any(const uint8_t *items, size_t count, uint32_t set);
static __attribute__((noinline, cold, unused)) size_t kova_find_any_ask(const uint8_t *items, size_t count, size_t from, uint32_t set) {
    (void)kova_find_wide();
    return from + kova_find_any(items + from, count - from, set);
}
static __attribute__((noinline, cold, unused)) size_t kova_find_last_any_ask(const uint8_t *items, size_t count, size_t end, uint32_t set) {
    (void)kova_find_wide();
    const size_t j = kova_find_last_any(items, end, set);
    return j < end ? j : count;
}
#endif

static inline __attribute__((unused, always_inline)) size_t kova_find_any_n(const uint8_t *items, size_t count, uint32_t set, int n) {
    enum { L = KOVA_FIND_LANE_BITS };
    const kova_find_set w = kova_find_set_of((uint8_t)set, (uint8_t)(set >> 8), (uint8_t)(set >> 16));
    // The first 16 bytes with one load where they are in one page, so that a short range costs the
    // same wherever it starts; else the first block, its bytes before `items` shifted out. Those
    // past the end are masked. The next block is aligned either way.
    uint64_t mask;
    size_t done = 16;
    if (__builtin_expect(((uintptr_t)items & 4095) <= 4096 - 16, 1)) {
        mask = kova_find_eqs_mask(kova_find_set_eq_any(items, w, n));
    } else {
        const size_t skip = (uintptr_t)items & 15;
        mask = kova_find_set16(items - skip, w, n) >> (skip * L);
        done -= skip;
    }
    if (count < done) mask &= ((uint64_t)1 << (count * L)) - 1;
    if (mask != 0) return (size_t)__builtin_ctzll(mask) / L;
    if (count <= done) return count;
    const uint8_t *at = (const uint8_t *)(((uintptr_t)items + 16) & ~(uintptr_t)15);
    done = (size_t)(at - items);
    // Four whole blocks at a time, one test for all 64 bytes, to the end or, in a range that
    // goes on for 128 bytes past its first `KOVA_FIND_WIDE_FROM`, to there (`to`), and then on
    // with the processor's wider blocks where it has them; one test of the loop's end either
    // way.
    size_t to = count;
#ifdef KOVA_FIND_WIDE
    if (n < 4 && count >= KOVA_FIND_WIDE_FROM + 128) to = KOVA_FIND_WIDE_FROM;
again:
#endif
    for (; to - done >= 64; done += 64, at += 64) {
        const kova_find_eqs e0 = kova_find_set_eq(at, w, n), e1 = kova_find_set_eq(at + 16, w, n);
        const kova_find_eqs e2 = kova_find_set_eq(at + 32, w, n), e3 = kova_find_set_eq(at + 48, w, n);
        if (kova_find_eqs_mask(kova_find_eqs_or(kova_find_eqs_or(e0, e1), kova_find_eqs_or(e2, e3))) != 0) {
            const uint64_t m0 = kova_find_eqs_mask(e0), m1 = kova_find_eqs_mask(e1);
            const uint64_t m2 = kova_find_eqs_mask(e2), m3 = kova_find_eqs_mask(e3);
            // A bit a byte: the four masks in one, with no branch on which holds the byte, which
            // a search for a line's end would mispredict line after line.
            if (L == 1) return done + (size_t)__builtin_ctzll(m0 | m1 << 16 | m2 << 32 | m3 << 48);
            if (m0 != 0) return done + (size_t)__builtin_ctzll(m0) / L;
            if (m1 != 0) return done + 16 + (size_t)__builtin_ctzll(m1) / L;
            if (m2 != 0) return done + 32 + (size_t)__builtin_ctzll(m2) / L;
            return done + 48 + (size_t)__builtin_ctzll(m3) / L;
        }
    }
#ifdef KOVA_FIND_WIDE
    if (to != count) {
        const int wide = kova_find_wide_known();
        if (wide != 0) return wide > 0 ? kova_find_any_wide_run(items, count, done, set, n) : kova_find_any_ask(items, count, done, set);
        to = count;
        goto again;
    }
#endif
    // The rest, a block at a time; the last masked to the bytes in range.
    for (; done < count; done += 16, at += 16) {
        mask = kova_find_set16(at, w, n);
        if (count - done < 16) mask &= ((uint64_t)1 << ((count - done) * L)) - 1;
        if (mask != 0) return done + (size_t)__builtin_ctzll(mask) / L;
    }
    return count;
}

static inline __attribute__((unused, always_inline)) size_t kova_find_last_any_n(const uint8_t *items, size_t count, uint32_t set, int n) {
    enum { L = KOVA_FIND_LANE_BITS };
    const kova_find_set w = kova_find_set_of((uint8_t)set, (uint8_t)(set >> 8), (uint8_t)(set >> 16));
    // The block of the last byte: its bytes past the end masked, and those before `items`.
    const uint8_t *at = (const uint8_t *)(((uintptr_t)(items + count - 1)) & ~(uintptr_t)15);
    const size_t in = (size_t)(items + count - at);
    uint64_t mask = kova_find_set16(at, w, n);
    if (in < 16) mask &= ((uint64_t)1 << (in * L)) - 1;
    if (at < items) mask &= ~(((uint64_t)1 << ((size_t)(items - at) * L)) - 1);
    if (mask != 0) return (size_t)(at - items) + (size_t)(63 - __builtin_clzll(mask)) / L;
    if (at <= items) return count;
    // The bytes before `at` still to search, four whole blocks at a time while there are, then
    // a block at a time, the first masked to the bytes in range.
    // As forward, in a range that goes on for 128 bytes past its last `KOVA_FIND_WIDE_FROM`,
    // those first (to `stop`), then on with the processor's wider blocks.
    size_t left = (size_t)(at - items), stop = 0;
#ifdef KOVA_FIND_WIDE
    if (count >= KOVA_FIND_WIDE_FROM + 128) stop = count - KOVA_FIND_WIDE_FROM;
again:
#endif
    for (; left - stop >= 64; left -= 64) {
        at -= 64;
        const kova_find_eqs e0 = kova_find_set_eq(at, w, n), e1 = kova_find_set_eq(at + 16, w, n);
        const kova_find_eqs e2 = kova_find_set_eq(at + 32, w, n), e3 = kova_find_set_eq(at + 48, w, n);
        if (kova_find_eqs_mask(kova_find_eqs_or(kova_find_eqs_or(e0, e1), kova_find_eqs_or(e2, e3))) != 0) {
            const uint64_t m0 = kova_find_eqs_mask(e0), m1 = kova_find_eqs_mask(e1);
            const uint64_t m2 = kova_find_eqs_mask(e2), m3 = kova_find_eqs_mask(e3);
            const size_t base = (size_t)(at - items);
            if (L == 1) return base + (size_t)(63 - __builtin_clzll(m0 | m1 << 16 | m2 << 32 | m3 << 48));
            if (m3 != 0) return base + 48 + (size_t)(63 - __builtin_clzll(m3)) / L;
            if (m2 != 0) return base + 32 + (size_t)(63 - __builtin_clzll(m2)) / L;
            if (m1 != 0) return base + 16 + (size_t)(63 - __builtin_clzll(m1)) / L;
            return base + (size_t)(63 - __builtin_clzll(m0)) / L;
        }
    }
#ifdef KOVA_FIND_WIDE
    if (stop != 0) {
        const int wide = kova_find_wide_known();
        if (wide != 0) return wide > 0 ? kova_find_last_any_wide_run(items, count, left, set, n) : kova_find_last_any_ask(items, count, left, set);
        stop = 0;
        goto again;
    }
#endif
    while (left > 0) {
        at -= 16;
        mask = kova_find_set16(at, w, n);
        if (left < 16) {
            mask &= ~(((uint64_t)1 << ((16 - left) * L)) - 1);
            left = 0;
        } else {
            left -= 16;
        }
        if (mask != 0) return (size_t)(at - items) + (size_t)(63 - __builtin_clzll(mask)) / L;
    }
    return count;
}
#endif

// The index of the first `b` in the `count` bytes at `items`, or `count` when there is none.
// `items` may be NULL when `count` is 0.
static inline __attribute__((unused)) size_t kova_find_byte(const uint8_t *items, size_t count, uint8_t b) {
    if (count == 0) return 0;
#ifdef KOVA_FIND_LANE_BITS
    return kova_find_any_n(items, count, b * 0x010101u, 1);
#else
    const uint8_t *p = memchr(items, b, count);
    return p == NULL ? count : (size_t)(p - items);
#endif
}

// Keep the multi-byte search out of the one-byte field path. Inlining it adds a branch
// there on arm64 Linux, paid once per field even for a separator like `/`.
static __attribute__((noinline, unused)) size_t kova_find_apart(const uint8_t *items, size_t count, const uint8_t *part, size_t n) {
    return kova_find(items, count, part, n);
}

// Split fields often end within 32 bytes. Check two unaligned blocks, both wholly
// inside the range. Keep this first look out of longer searches such as lines.
static inline __attribute__((unused)) size_t kova_find_field(const uint8_t *items, size_t count, const uint8_t *part, size_t n) {
    if (n != 1) return kova_find_apart(items, count, part, n);
#ifdef KOVA_FIND_LANE_BITS
    if (count >= 32) {
        const kova_find_set w = kova_find_set_of(*part, *part, *part);
        const uint64_t lo = kova_find_eqs_mask(kova_find_set_eq_any(items, w, 1));
        const uint64_t hi = kova_find_eqs_mask(kova_find_set_eq_any(items + 16, w, 1));
#if KOVA_FIND_LANE_BITS == 1
        const uint64_t mask = lo | (hi << 16);
        if (mask != 0) return (size_t)__builtin_ctzll(mask);
#else
        if (lo != 0) return (size_t)__builtin_ctzll(lo) / KOVA_FIND_LANE_BITS;
        if (hi != 0) return 16 + (size_t)__builtin_ctzll(hi) / KOVA_FIND_LANE_BITS;
#endif
        return 32 + kova_find_byte(items + 32, count - 32, *part);
    }
#endif
    return kova_find_byte(items, count, *part);
}

// The index of the first of the `count` bytes at `items` in `set`, or `count` when there is
// none. `items` may be NULL when `count` is 0.
static inline __attribute__((unused)) size_t kova_find_any(const uint8_t *items, size_t count, uint32_t set) {
    const uint8_t b0 = (uint8_t)set, b1 = (uint8_t)(set >> 8), b2 = (uint8_t)(set >> 16);
    if (b0 == b1 && b0 == b2) return kova_find_byte(items, count, b0);
    if (count == 0) return 0;
#ifdef KOVA_FIND_LANE_BITS
    if (b1 == b2 || b0 == b2) return kova_find_any_n(items, count, set, 2);
    if (b0 == b1) return kova_find_any_n(items, count, (uint32_t)b0 | (uint32_t)b2 << 8 | (uint32_t)b2 << 16, 2);
    return kova_find_any_n(items, count, set, 3);
#else
    for (size_t i = 0; i < count; i++)
        if (kova_find_in_set(items[i], set)) return i;
    return count;
#endif
}

// The index of the first of the `count` bytes at `items` that is below 0x20, `a` or `b`, or
// `count` when there is none. `items` may be NULL when `count` is 0.
//
// Where the range holds 16 bytes, the first 16 are one load inside it, with nothing to mask: most
// of a JSON document's strings end there, and the page test and the mask cost a dozen instructions.
static inline __attribute__((unused)) size_t kova_find_control(const uint8_t *items, size_t count, uint8_t a, uint8_t b) {
#ifdef KOVA_FIND_LANE_BITS
    const uint32_t set = (uint32_t)a | (uint32_t)b << 8;
    if (count < 16) return count == 0 ? 0 : kova_find_any_n(items, count, set, 4);
    const uint64_t mask = kova_find_eqs_mask(kova_find_set_eq_any(items, kova_find_set_of(a, b, 0), 4));
    if (mask != 0) return (size_t)__builtin_ctzll(mask) / KOVA_FIND_LANE_BITS;
    if (count == 16) return count;
    return 16 + kova_find_any_n(items + 16, count - 16, set, 4);
#else
    for (size_t i = 0; i < count; i++)
        if (items[i] < 0x20 || items[i] == a || items[i] == b) return i;
    return count;
#endif
}

// The index of the last of the `count` bytes at `items` in `set`, or `count` when there is
// none. `items` may be NULL when `count` is 0.
static inline __attribute__((unused)) size_t kova_find_last_any(const uint8_t *items, size_t count, uint32_t set) {
    if (count == 0) return 0;
#ifdef KOVA_FIND_LANE_BITS
    const uint8_t b0 = (uint8_t)set, b1 = (uint8_t)(set >> 8), b2 = (uint8_t)(set >> 16);
    if (b0 == b1 && b0 == b2) return kova_find_last_any_n(items, count, set, 1);
    if (b1 == b2 || b0 == b2) return kova_find_last_any_n(items, count, set, 2);
    if (b0 == b1) return kova_find_last_any_n(items, count, (uint32_t)b0 | (uint32_t)b2 << 8 | (uint32_t)b2 << 16, 2);
    return kova_find_last_any_n(items, count, set, 3);
#else
    for (size_t i = count; i > 0; i--)
        if (kova_find_in_set(items[i - 1], set)) return i - 1;
    return count;
#endif
}
