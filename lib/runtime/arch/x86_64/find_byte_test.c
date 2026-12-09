// `kova_find_byte` (`find_byte.h`) against a byte loop: every alignment and length 0..64 with
// the byte at each place and just outside the range, ranges that end or start at a page with
// no access beside it, and random ranges. `system_cc.zig`'s test compiles and runs it.
#include "find_byte.h"

#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <unistd.h>

#if defined(KOVA_FIND_BYTE_LIBC) && !defined(KOVA_FIND_BYTE_TEST_LIBC)
#error "the SSE2 search is not compiled: build without sanitizers on x86-64"
#endif

static size_t reference(const uint8_t *items, size_t count, uint8_t b) {
    for (size_t i = 0; i < count; i++)
        if (items[i] == b) return i;
    return count;
}

static unsigned long failures;

static void check(const uint8_t *items, size_t count, uint8_t b, const char *what) {
    const size_t want = reference(items, count, b), got = kova_find_byte(items, count, b);
    if (got == want) return;
    if (failures++ < 20)
        fprintf(stderr, "%s: offset %zu count %zu byte %u: got %zu, want %zu\n", what,
                (size_t)((uintptr_t)items & 63), count, b, got, want);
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
    }
}

int main(void) {
    alignments();
    pages();
    random_ranges();
    if (failures != 0) {
        fprintf(stderr, "%lu failures\n", failures);
        return 1;
    }
    printf("find_byte: alignments, pages and random ranges agree\n");
    return 0;
}
