// `kova_find_byte` (`arch/<processor>/find_byte.h`), `kova_find_any`, `kova_find_last_any`,
// `kova_find_control` and `kova_find` (`find.h`) against byte loops: every alignment and
// length 0..64 (and lengths about each multiple of 32 to 800) with the byte or part at each
// place and outside the range, ranges that end or start at a page with no access beside it,
// parts of each length to 40 at each place of short ranges beside such a page, ranges that
// cross from one page into the next, random ranges, and a part whose rare bytes are
// everywhere; on x86-64 with SSE2 alone and with AVX2. `system_cc.test.kova`'s test compiles and
// runs it.
#define _GNU_SOURCE
// The wider blocks from 256 bytes in, not a KB, so the lengths below reach them.
#define KOVA_FIND_WIDE_FROM 256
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

static void check_set(const uint8_t *items, size_t count, uint32_t set, size_t first, size_t last, const char *what) {
    size_t got = kova_find_any(items, count, set);
    if (got != first && failures++ < 20)
        fprintf(stderr, "%s, any: offset %zu count %zu set %06x: got %zu, want %zu\n", what,
                (size_t)((uintptr_t)items & 63), count, set, got, first);
    got = kova_find_last_any(items, count, set);
    if (got != last && failures++ < 20)
        fprintf(stderr, "%s, last any: offset %zu count %zu set %06x: got %zu, want %zu\n", what,
                (size_t)((uintptr_t)items & 63), count, set, got, last);
}

// `kova_find_control` for the bytes below 0x20, `a` and `b`.
static size_t control_reference(const uint8_t *items, size_t count, uint8_t a, uint8_t b) {
    size_t want = 0;
    while (want < count && items[want] >= 0x20 && items[want] != a && items[want] != b) want++;
    return want;
}

static void check_control(const uint8_t *items, size_t count, uint8_t a, uint8_t b, size_t want, const char *what) {
    const size_t got = kova_find_control(items, count, a, b);
    if (got != want && failures++ < 20)
        fprintf(stderr, "%s, control: offset %zu count %zu bytes %02x, %02x: got %zu, want %zu\n", what,
                (size_t)((uintptr_t)items & 63), count, a, b, got, want);
}

// The search for a control byte with each byte alone in bytes it passes.
static void controls(void) {
    static _Alignas(16) uint8_t buf[128];
    for (int b = 0; b < 256; b++)
        for (size_t at = 0; at < 100; at++) {
            memset(buf, at & 1 ? 0x20 : 0xff, sizeof buf);
            buf[at + 3] = (uint8_t)b;
            check_control(buf + 3, 100, '"', '\\', control_reference(buf + 3, 100, '"', '\\'), "each byte");
            check_control(buf + 3, 100, 0x7f, 0x7f, control_reference(buf + 3, 100, 0x7f, 0x7f), "each byte");
        }
}

// Besides `b`, the sets add only 'y' and 'z'. Neither occurs in these ranges, so one
// forward and one backward byte loop give the answers for all three sets and `find_byte`.
static void check(const uint8_t *items, size_t count, uint8_t b, const char *what) {
    const size_t first = reference(items, count, b);
    size_t last = count;
    if (first < count) {
        do last--; while (items[last] != b);
    }
    const size_t got = kova_find_byte(items, count, b);
    if (got != first && failures++ < 20)
        fprintf(stderr, "%s: offset %zu count %zu byte %u: got %zu, want %zu\n", what,
                (size_t)((uintptr_t)items & 63), count, b, got, first);
    const size_t field = kova_find_field(items, count, &b, 1);
    if (field != first && failures++ < 20)
        fprintf(stderr, "%s: field offset %zu count %zu byte %u: got %zu, want %zu\n", what,
                (size_t)((uintptr_t)items & 63), count, b, field, first);
    check_set(items, count, b | 0x7a7900u, first, last, what);
    check_set(items, count, b * 0x010101u, first, last, what);
    check_set(items, count, (uint32_t)b << 16 | (uint32_t)b << 8 | 0x7a, first, last, what);
    const size_t control = control_reference(items, count, b, 0x7a);
    check_control(items, count, b, 0x7a, control, what);
    check_control(items, count, 0x7a, b, control, what);
}

// The places of a range of `count` bytes at `items` a search is tried with its byte at: every
// place of a range to 64 bytes; of a longer one, those within 40 bytes of either end and those
// within 2 of a 32-byte boundary, where the loops of blocks of 16 and of 32 and the switch from
// one to the other stop.
static int edge(const uint8_t *items, size_t count, size_t i) {
    const size_t line = (uintptr_t)(items + i) & 31;
    return count <= 64 || i < 40 || i + 40 >= count || line < 2 || line >= 30;
}

// Each alignment of a 64-byte line and each length 0..64, and of a 32-byte block and the
// lengths within 1 of a multiple of 32 to 801, past the switch to wider blocks
// (`kova_find_any_wide_run`); the byte nowhere, at each place (`edge`), at each place with a
// second after it (to 64 bytes), and at every place outside the range alone.
static void alignments(void) {
    static _Alignas(64) uint8_t buf[64 * 15];
    for (size_t off = 0; off < 64; off++) {
        for (size_t count = 0; count <= 801; count += count < 64 || count % 32 != 1 ? 1 : 30) {
            if (count > 64 && off >= 32) break;
            uint8_t *items = buf + 64 + off;
            memset(buf, 'x', sizeof buf);
            check(items, count, 'b', "absent");
            memset(buf, 'b', sizeof buf);
            memset(items, 'x', count);
            check(items, count, 'b', "outside");
            // A byte read past the end and not masked is found at `count` or after: at `count`,
            // which a search that finds nothing returns too, only where that byte is one.
            items[-1] = items[count] = 'x';
            check(items, count, 'b', "outside, past the next");
            memset(buf, 'x', sizeof buf);
            for (size_t i = 0; i < count; i++) {
                if (!edge(items, count, i)) continue;
                items[i] = 'b';
                check(items, count, 'b', "one");
                if (i + 1 < count && count <= 64) {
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
    for (size_t count = 0; count <= 800; count += count < 200 ? 1 : 7) {
        check(hi - count, count, 'b', "page end, absent");
        check(lo, count, 'b', "page start, absent");
        for (size_t i = 0; i < count; i++) {
            if (!edge(lo, count, i) && !edge(hi - count, count, i)) continue;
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

// Ranges that start in the last 32 bytes of a 4 KiB page and go on into the next, both mapped: the
// first look is then an aligned block that holds fewer than 16 bytes of the range. The byte
// nowhere, everywhere outside the range, and at each place.
static void crossings(void) {
    static _Alignas(4096) uint8_t buf[2 * 4096];
    for (size_t before = 0; before <= 32; before++) {
        uint8_t *items = buf + 4096 - before;
        for (size_t count = 0; count <= 200; count++) {
            memset(buf, 'x', sizeof buf);
            check(items, count, 'b', "crossing, absent");
            memset(buf, 'b', sizeof buf);
            memset(items, 'x', count);
            check(items, count, 'b', "crossing, outside");
            items[-1] = items[count] = 'x';
            check(items, count, 'b', "crossing, outside, past the next");
            for (size_t i = 0; i < count; i++) {
                items[i] = 'b';
                check(items, count, 'b', "crossing, one");
                items[i] = 'x';
            }
        }
    }
}

// Random ranges of a random buffer over a few byte values, so most searches end in a match
// some way in; lengths to a few hundred, to cross the four-block loop at every phase.
static void random_ranges(void) {
    enum { size = 1 << 16 };
    static _Alignas(64) uint8_t buf[size];
    uint64_t seed = 0x9e3779b97f4a7c15u;
    for (unsigned round = 0; round < 200000; round++) {
        if (round % 10000 == 0) {
            // At most 249 values from 0x7e, wrapping through 0x76: no 'y' or 'z' (`check`).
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
        const uint32_t set = (uint32_t)(0x7e7e7e + (seed & 0x030303));
        check_set(buf + start, count, set, any_reference(buf + start, count, set),
                  last_any_reference(buf + start, count, set), "random");
    }
}

static size_t part_reference(const uint8_t *items, size_t count, const uint8_t *part, size_t n) {
    for (size_t i = 0; i + n <= count; i++)
        if (memcmp(items + i, part, n) == 0) return i;
    return count;
}

static void check_part(const uint8_t *items, size_t count, const uint8_t *part, size_t n, const char *what) {
    const size_t want = part_reference(items, count, part, n), got = kova_find(items, count, part, n);
    const size_t field = kova_find_field(items, count, part, n);
    if (field != want && failures++ < 20)
        fprintf(stderr, "%s: field count %zu part length %zu: got %zu, want %zu\n", what, count, n, field, want);
    if (n >= 2 && n <= 16 && n <= count) {
        size_t last = count;
        for (size_t i = 0; i <= count - n; i++)
            if (memcmp(items + i, part, n) == 0) last = i;
        const size_t back = kova_find_last_short(items, count, part, n);
        if (back != last && failures++ < 20)
            fprintf(stderr, "%s: last count %zu part length %zu: got %zu, want %zu\n", what, count, n, back, last);
    }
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

#ifdef KOVA_FIND_WIDE
// The first search of a program, before the processor is asked: `got` from a search that has
// passed `KOVA_FIND_WIDE_FROM` bytes, and asked, against `want`.
static void asked(size_t got, size_t want, const char *what, uint32_t set) {
    if (got != want && failures++ < 20) fprintf(stderr, "first ask, %s: set %06x: got %zu, want %zu\n", what, set, got, want);
    if (kova_find_cpu_state == 0 && failures++ < 20) fprintf(stderr, "first ask, %s: the processor not asked\n", what);
}
#endif

static void byte_all(void) {
    alignments();
    pages();
    crossings();
    random_ranges();
}

// Parts of 1 to 40 bytes in each range of up to 150 that ends at a page with no access after it,
// and in each that starts at one with none before it: the part nowhere, then at each place, with
// near matches (its first and last byte right, one between wrong; and zero bytes) all around.
static void part_short(void) {
    const size_t page = (size_t)sysconf(_SC_PAGESIZE);
    uint8_t *map = mmap(NULL, 3 * page, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (map == MAP_FAILED || mprotect(map, page, PROT_NONE) != 0 || mprotect(map + 2 * page, page, PROT_NONE) != 0) {
        perror("mmap");
        exit(2);
    }
    uint8_t *lo = map + page, *hi = map + 2 * page, part[40], text[150];
    for (size_t n = 1; n <= sizeof part; n++) {
        for (size_t k = 0; k < n; k++) part[k] = (uint8_t)('a' + k % 23);
        for (int zero = 0; zero < 2; zero++) {
            // A part that ends in a zero byte, as the bytes past a range of under 16 do in the search.
            if (zero) part[n - 1] = 0;
            for (size_t count = 0; count <= sizeof text; count++) {
                for (int near = 0; near < 2; near++) {
                    for (size_t k = 0; k < count; k++) text[k] = near ? part[k % n] : 'x';
                    if (near && n > 2)
                        for (size_t k = n / 2; k < count; k += n) text[k] = 'x';
                    for (size_t at = 0; at <= count; at++) {
                        // `at` == `count`: the part nowhere, or where it happens to be.
                        const int in = at < count && at + n <= count;
                        if (!in && at != count) continue;
                        for (int end = 0; end < 2; end++) {
                            uint8_t *items = end ? hi - count : lo;
                            memcpy(items, text, count);
                            if (in) memcpy(items + at, part, n);
                            check_part(items, count, part, n, end ? "short, page end" : "short, page start");
                        }
                    }
                }
            }
        }
    }
    munmap(map, 3 * page);
}

static void part_all(void) {
    part_alignments();
    part_short();
    part_pages();
    part_random();
    part_everywhere();
    part_linear();
}

int main(void) {
#ifdef __x86_64__
    // The byte and substring searches with each width: SSE2's, then AVX2's where this
    // processor has it.
    const int avx2 = kova_find_avx2();
    kova_find_cpu_state = KOVA_CPU_KNOWN;
    byte_all();
    part_all();
    if (avx2) {
        kova_find_cpu_state = KOVA_CPU_KNOWN | KOVA_CPU_AVX2;
        byte_all();
        part_all();
    } else {
        printf("find: no AVX2 here, its searches not run\n");
    }
#ifdef KOVA_FIND_WIDE
    // A search long enough for the wider blocks before the processor is asked: it asks, then
    // searches on for the same bytes, a zero byte not among them; forward to a byte near the
    // end, back to one near the start. The sets: one byte, three, `b` twice then another, and
    // another then `b` twice.
    static uint8_t far[4096];
    const uint32_t sets[] = {0x626262u, 0x7a7962u, 0x7a6262u, 0x62627au};
    memset(far, 'x', sizeof far);
    far[2000] = 0;
    for (int back = 0; back < 2; back++) {
        far[back ? 3 : sizeof far - 2] = 'b';
        const uint8_t *items = far + 1;
        const size_t count = sizeof far - 1;
        for (size_t k = 0; k < sizeof sets / sizeof *sets; k++) {
            kova_find_cpu_state = 0;
            if (back) asked(kova_find_last_any(items, count, sets[k]), last_any_reference(items, count, sets[k]), "last any", sets[k]);
            else asked(kova_find_any(items, count, sets[k]), any_reference(items, count, sets[k]), "any", sets[k]);
        }
        kova_find_cpu_state = 0;
        if (!back) asked(kova_find_byte(items, count, 'b'), reference(items, count, 'b'), "byte", 'b');
        far[back ? 3 : sizeof far - 2] = 'x';
    }
#endif
#else
    byte_all();
    part_all();
#endif
    controls();
    two_way();
    if (failures != 0) {
        fprintf(stderr, "%lu failures\n", failures);
        return 1;
    }
    printf("find: alignments, pages and random ranges agree\n");
    return 0;
}
