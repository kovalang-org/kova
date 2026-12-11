// `kova_find_byte` (`arch/<processor>/find_byte.h`), `kova_find_any`, `kova_find_last_any` and
// `kova_find` (`find.h`) against byte loops: every alignment and length 0..64 with the byte or
// part at each place and just outside the range, ranges that end or start at a page with no
// access beside it, random ranges, and a part whose rare bytes are everywhere. `system_cc.zig`'s
// test compiles and runs it.
#define _GNU_SOURCE
#include "find_byte.h"
#include "find.h"

#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <unistd.h>

#if defined(KOVA_FIND_BYTE_LIBC) && !defined(KOVA_FIND_BYTE_TEST_LIBC)
#error "the vector byte search is not compiled: build without sanitizers"
#endif
#ifndef KOVA_FIND_PAIR_SHIFT
#error "the vector substring search is not compiled"
#endif
#if !defined(KOVA_FIND_LANE_BITS) && !defined(KOVA_FIND_BYTE_TEST_LIBC)
#error "the vector search for any of three bytes is not compiled"
#endif

static size_t reference(const uint8_t *items, size_t count, uint8_t b) {
    for (size_t i = 0; i < count; i++)
        if (items[i] == b) return i;
    return count;
}

static unsigned long failures;

static void check_any(const uint8_t *items, size_t count, uint8_t b, const char *what);

// `kova_find_byte`, then the searches for any of three bytes, `b` among them.
static void check(const uint8_t *items, size_t count, uint8_t b, const char *what) {
    check_any(items, count, b, what);
    const size_t want = reference(items, count, b), got = kova_find_byte(items, count, b);
    if (got == want) return;
    if (failures++ < 20)
        fprintf(stderr, "%s: offset %zu count %zu byte %u: got %zu, want %zu\n", what,
                (size_t)((uintptr_t)items & 63), count, b, got, want);
}

static size_t any_reference(const uint8_t *items, size_t count, uint32_t set) {
    for (size_t i = 0; i < count; i++)
        if (kova_find_in_set(items[i], set)) return i;
    return count;
}

static size_t last_any_reference(const uint8_t *items, size_t count, uint32_t set) {
    for (size_t i = count; i > 0; i--)
        if (kova_find_in_set(items[i - 1], set)) return i - 1;
    return count;
}

static void check_set(const uint8_t *items, size_t count, uint32_t set, const char *what) {
    size_t want = any_reference(items, count, set), got = kova_find_any(items, count, set);
    if (got != want && failures++ < 20)
        fprintf(stderr, "%s, any: offset %zu count %zu set %06x: got %zu, want %zu\n", what,
                (size_t)((uintptr_t)items & 63), count, set, got, want);
    want = last_any_reference(items, count, set), got = kova_find_last_any(items, count, set);
    if (got != want && failures++ < 20)
        fprintf(stderr, "%s, last any: offset %zu count %zu set %06x: got %zu, want %zu\n", what,
                (size_t)((uintptr_t)items & 63), count, set, got, want);
}

// `kova_find_any` and `kova_find_last_any` for `b` with two other bytes, the same byte three
// times, and `b` twice with another.
static void check_any(const uint8_t *items, size_t count, uint8_t b, const char *what) {
    check_set(items, count, b | 0x7a7900u, what);
    check_set(items, count, b * 0x010101u, what);
    check_set(items, count, (uint32_t)b << 16 | (uint32_t)b << 8 | 0x7a, what);
}

// Each alignment of a 64-byte line and each length 0..64; the byte nowhere, at each place, at
// each place with a second after it, and only just before and after the range.
static void alignments(void) {
    static _Alignas(64) uint8_t buf[64 * 4];
    for (size_t off = 0; off < 64; off++) {
        for (size_t count = 0; count <= 64; count++) {
            uint8_t *items = buf + 64 + off;
            memset(buf, 'x', sizeof buf);
            check(items, count, 'b', "absent");
            items[-1] = 'b';
            items[count] = 'b';
            check(items, count, 'b', "outside");
            for (size_t i = 0; i < count; i++) {
                items[i] = 'b';
                check(items, count, 'b', "one");
                if (i + 1 < count) {
                    items[count - 1] = 'b';
                    check(items, count, 'b', "two");
                    items[count - 1] = 'x';
                }
                items[i] = 'x';
            }
        }
    }
    check(NULL, 0, 0, "null");
}

// Ranges ending on a page's last byte with the next page unmapped, and starting on a page's
// first byte with the page before unmapped: a read past either faults.
static void pages(void) {
    const size_t page = (size_t)sysconf(_SC_PAGESIZE);
    uint8_t *map = mmap(NULL, 3 * page, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (map == MAP_FAILED) {
        perror("mmap");
        exit(2);
    }
    if (mprotect(map, page, PROT_NONE) != 0 || mprotect(map + 2 * page, page, PROT_NONE) != 0) {
        perror("mprotect");
        exit(2);
    }
    uint8_t *lo = map + page, *hi = map + 2 * page;
    memset(lo, 'x', page);
    for (size_t count = 0; count <= 200; count++) {
        check(hi - count, count, 'b', "page end, absent");
        check(lo, count, 'b', "page start, absent");
        for (size_t i = 0; i < count; i++) {
            hi[(ptrdiff_t)i - (ptrdiff_t)count] = 'b';
            check(hi - count, count, 'b', "page end");
            hi[(ptrdiff_t)i - (ptrdiff_t)count] = 'x';
            lo[i] = 'b';
            check(lo, count, 'b', "page start");
            lo[i] = 'x';
        }
    }
    check(lo, page, 'b', "whole page, absent");
    hi[-1] = 'b';
    check(lo, page, 'b', "whole page, last");
    munmap(map, 3 * page);
}

// Random ranges of a random buffer over a few byte values, so most searches end in a match
// some way in; lengths to a few hundred, to cross the four-block loop at every phase.
static void random_ranges(void) {
    enum { size = 1 << 16 };
    static _Alignas(64) uint8_t buf[size];
    uint64_t seed = 0x9e3779b97f4a7c15u;
    for (unsigned round = 0; round < 200000; round++) {
        if (round % 10000 == 0) {
            const unsigned spread = 2u + round / 10000 * 13;
            for (size_t i = 0; i < size; i++) {
                seed = seed * 6364136223846793005u + 1442695040888963407u;
                buf[i] = (uint8_t)(0x7e + (seed >> 33) % spread);
            }
        }
        seed = seed * 6364136223846793005u + 1442695040888963407u;
        const size_t count = (size_t)(seed >> 20) % (round % 8 == 0 ? 4096 : 300);
        const size_t start = (size_t)(seed >> 40) % (size - count);
        check(buf + start, count, (uint8_t)(0x7e + (seed >> 8) % 6), "random");
        // Any of three of the bytes the buffer holds, so the first and the last found are far
        // apart.
        check_set(buf + start, count, (uint32_t)(0x7e7e7e + (seed & 0x030303)), "random");
    }
}

static size_t part_reference(const uint8_t *items, size_t count, const uint8_t *part, size_t n) {
    for (size_t i = 0; i + n <= count; i++)
        if (memcmp(items + i, part, n) == 0) return i;
    return count;
}

static void check_part(const uint8_t *items, size_t count, const uint8_t *part, size_t n, const char *what) {
    const size_t want = part_reference(items, count, part, n), got = kova_find(items, count, part, n);
    if (got == want) return;
    if (failures++ < 20)
        fprintf(stderr, "%s: offset %zu count %zu part %.*s: got %zu, want %zu\n", what,
                (size_t)((uintptr_t)items & 63), count, (int)n, (const char *)part, got, want);
}

// Parts of 2 to 40 bytes, whose rarest bytes (`Q`, `Z`, `j`) come first, last or between.
static const char *const parts[] = {"Qe", "eQ", "QZ", "Sherlock Holmes", "a Zebra quietly jumps",
                                    "QxxxxxxxxxxxxxxxxxxZ", "e e e e e e e e e e e e e e e e e e e Q",
                                    "jQ0123456789abcdefghijklmnopqrstuvwxyzZ"};

// Each alignment of a 16-byte block and each range length 0..100, the part nowhere, at each
// place, there with its last or first byte wrong (both rare bytes still matching, for most
// parts), and over either end of the range.
static void part_alignments(void) {
    static _Alignas(64) uint8_t buf[64 * 4];
    for (size_t p = 0; p < sizeof parts / sizeof parts[0]; p++) {
        const uint8_t *part = (const uint8_t *)parts[p];
        const size_t n = strlen(parts[p]);
        for (size_t off = 0; off < 16; off++) {
            for (size_t count = 0; count <= 100; count++) {
                uint8_t *items = buf + 64 + off;
                memset(buf, 'x', sizeof buf);
                check_part(items, count, part, n, "absent");
                memcpy(items + (ptrdiff_t)count - (ptrdiff_t)n + 1, part, n);
                check_part(items, count, part, n, "over the end");
                memset(buf, 'x', sizeof buf);
                memcpy(items - 1, part, n);
                check_part(items, count, part, n, "over the start");
                memset(buf, 'x', sizeof buf);
                for (size_t i = 0; i + n <= count; i++) {
                    memcpy(items + i, part, n);
                    check_part(items, count, part, n, "one");
                    items[i + n - 1] ^= 1;
                    check_part(items, count, part, n, "last byte wrong");
                    items[i + n - 1] ^= 1;
                    items[i] ^= 1;
                    check_part(items, count, part, n, "first byte wrong");
                    memset(items + i, 'x', n);
                }
            }
        }
    }
    check_part(NULL, 0, (const uint8_t *)"ab", 2, "null");
}

// Ranges ending on a page's last byte with the next page unmapped, and starting on a page's
// first byte with the page before unmapped.
static void part_pages(void) {
    const size_t page = (size_t)sysconf(_SC_PAGESIZE);
    uint8_t *map = mmap(NULL, 3 * page, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (map == MAP_FAILED) {
        perror("mmap");
        exit(2);
    }
    if (mprotect(map, page, PROT_NONE) != 0 || mprotect(map + 2 * page, page, PROT_NONE) != 0) {
        perror("mprotect");
        exit(2);
    }
    uint8_t *lo = map + page, *hi = map + 2 * page;
    for (size_t p = 0; p < sizeof parts / sizeof parts[0]; p++) {
        const uint8_t *part = (const uint8_t *)parts[p];
        const size_t n = strlen(parts[p]);
        for (size_t count = 0; count <= 200; count++) {
            memset(lo, 'x', page);
            check_part(hi - count, count, part, n, "page end, absent");
            check_part(lo, count, part, n, "page start, absent");
            if (count < n) continue;
            memcpy(hi - n, part, n);
            check_part(hi - count, count, part, n, "page end");
            memcpy(lo, part, n);
            check_part(lo, count, part, n, "page start");
        }
    }
    munmap(map, 3 * page);
}

// Random ranges of a random buffer over a few byte values, rare ones among them, and parts cut
// from it (found, mostly) or made of the same values (mostly not), to 40 bytes.
static void part_random(void) {
    enum { size = 1 << 16 };
    static _Alignas(64) uint8_t buf[size];
    static const uint8_t values[] = {'Q', 'Z', 'e', ' ', 'j', 'x', '\n', 0xd0};
    uint64_t seed = 0x9e3779b97f4a7c15u;
    uint8_t part[40];
    for (unsigned round = 0; round < 100000; round++) {
        if (round % 10000 == 0) {
            const unsigned spread = 2u + round / 10000 % 7;
            for (size_t i = 0; i < size; i++) {
                seed = seed * 6364136223846793005u + 1442695040888963407u;
                buf[i] = values[(seed >> 33) % spread];
            }
        }
        seed = seed * 6364136223846793005u + 1442695040888963407u;
        const size_t count = (size_t)(seed >> 20) % (round % 8 == 0 ? 4096 : 300);
        const size_t start = (size_t)(seed >> 40) % (size - count);
        const size_t n = 2 + (size_t)(seed >> 8) % (sizeof part - 1);
        if (round % 2 == 0) {
            memcpy(part, buf + (size_t)(seed >> 30) % (size - n), n);
        } else {
            for (size_t i = 0; i < n; i++) {
                seed = seed * 6364136223846793005u + 1442695040888963407u;
                part[i] = values[(seed >> 33) % 8];
            }
        }
        check_part(buf + start, count, part, n, "random");
    }
}

// A part whose two rarest bytes are at every start of the range, but which matches only at its
// end or nowhere: the search gives up on them for `memmem` part way and still finds it.
static void part_everywhere(void) {
    enum { size = 1 << 16 };
    static uint8_t buf[size];
    const uint8_t *part = (const uint8_t *)"QQQQQQQQQQQQQQQQQQQQQQQQQQQQQQe";
    const size_t n = strlen((const char *)part);
    memset(buf, 'Q', size);
    check_part(buf, size, part, n, "everywhere, absent");
    for (size_t at = size - n; at > size - n - 40; at--) {
        memset(buf, 'Q', size);
        buf[at + n - 1] = 'e';
        check_part(buf, size, part, n, "everywhere");
    }
}

// The C library's `memmem` as a written static program links it (Zig's libc, whose
// Boyer-Moore-Horspool compares a window whole after a skip of one) and as macOS's is:
// quadratic. Counts the bytes it compares, which a linear search keeps to a few per byte.
static size_t memmem_compared;
void *memmem(const void *items, size_t count, const void *part, size_t n) {
    const uint8_t *h = items, *p = part;
    for (size_t i = 0; n <= count && i <= count - n; i++) {
        size_t k = 0;
        while (k < n && h[i + k] == p[k]) k++;
        memmem_compared += k + 1;
        if (k == n) return (void *)(h + i);
    }
    return NULL;
}

// A long part whose rarest bytes are at every start and which nowhere matches: the search
// stays linear with a quadratic `memmem` beside it.
static void part_linear(void) {
    enum { size = 1 << 16, n = 1000 };
    static uint8_t buf[size], part[n];
    memset(buf, 'a', size);
    memset(part, 'a', n - 1);
    part[n - 1] = ' ';
    memmem_compared = 0;
    check_part(buf, size, part, n, "linear");
    if (memmem_compared > 4 * (size_t)size) {
        failures++;
        fprintf(stderr, "linear: memmem compared %zu bytes of a %d-byte range\n", memmem_compared, size);
    }
}

// `kova_find_two_way` alone against the byte loop: parts of 1 to 24 bytes over two or three
// byte values, a short pattern repeated (periodic) and one byte of it changed or not, in
// ranges to 200 bytes of the same values, a repeat of the part's pattern or random.
static void two_way(void) {
    uint8_t part[24], buf[200];
    uint64_t seed = 0x2545f4914f6cdd1du;
    for (unsigned round = 0; round < 100000; round++) {
        seed = seed * 6364136223846793005u + 1442695040888963407u;
        const unsigned spread = 2 + (unsigned)(seed >> 60) % 2;
        const size_t n = 1 + (size_t)(seed >> 8) % sizeof part, unit = 1 + (size_t)(seed >> 16) % 5;
        const size_t count = (size_t)(seed >> 24) % sizeof buf;
        for (size_t i = 0; i < n; i++) {
            seed = seed * 6364136223846793005u + 1442695040888963407u;
            part[i] = i < unit ? (uint8_t)('a' + (seed >> 33) % spread) : part[i - unit];
        }
        if (round % 3 == 0) part[(size_t)(seed >> 40) % n] ^= 1;
        for (size_t i = 0; i < count; i++) {
            seed = seed * 6364136223846793005u + 1442695040888963407u;
            buf[i] = round % 2 == 0 ? part[i % unit] : (uint8_t)('a' + (seed >> 33) % spread);
        }
        const size_t want = part_reference(buf, count, part, n), got = kova_find_two_way(buf, count, part, n);
        if (got != want && failures++ < 20)
            fprintf(stderr, "two-way: count %zu part %.*s: got %zu, want %zu\n", count, (int)n, (const char *)part, got, want);
    }
}

static void part_all(void) {
    part_alignments();
    part_pages();
    part_random();
    part_everywhere();
    part_linear();
}

int main(void) {
    alignments();
    pages();
    random_ranges();
#ifdef __x86_64__
    // The substring search with each scan: SSE2's, then AVX2's where this processor has it.
    const int avx2 = kova_find_avx2();
    kova_find_cpu_state = KOVA_CPU_KNOWN;
    part_all();
    if (avx2) {
        kova_find_cpu_state = KOVA_CPU_KNOWN | KOVA_CPU_AVX2;
        part_all();
    } else {
        printf("find: no AVX2 here, its scan not run\n");
    }
#else
    part_all();
#endif
    two_way();
    if (failures != 0) {
        fprintf(stderr, "%lu failures\n", failures);
        return 1;
    }
    printf("find: alignments, pages and random ranges agree\n");
    return 0;
}
