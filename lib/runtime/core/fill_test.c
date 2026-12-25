// `kova_fill` (`fill.h`) against a byte loop, with the processor's own way of filling: every length
// 0..600 at every start mod 64; lengths beside each power of two to 128 KiB and beside the
// thresholds of `arch/<processor>/fill.h`, at starts across a cache line; each with byte 0, 0xff
// and others; and ranges that end or start at a page with no access beside them, in pages not
// touched before too. Each checks the bytes around the range as well. The probe
// `runtime-searches` compiles and runs it.
#define _GNU_SOURCE
#include "fill_arch.h"
#include "fill.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

#define LONGEST (131072 + 64)
#define AROUND 128
static uint8_t buffer[LONGEST + 2 * AROUND + 64] __attribute__((aligned(64)));
static unsigned long failures;

static void wrong(size_t at, size_t n, uint8_t byte, const char *what) {
    if (failures++ < 20) fprintf(stderr, "fill: %s: %zu bytes of %#x at %zu\n", what, n, byte, at);
}

// Whether each of the `n` bytes at `p` is `byte`.
static int all(const uint8_t *p, uint8_t byte, size_t n) {
    return n == 0 || (p[0] == byte && memcmp(p, p + 1, n - 1) == 0);
}

// Fill `n` bytes at `start` past the guard, over bytes that all differ from `byte`.
static void check(size_t start, size_t n, uint8_t byte) {
    const uint8_t other = (uint8_t)(byte ^ 0x5a);
    uint8_t *const at = buffer + AROUND + start;
    memset(at - AROUND, other, n + 2 * AROUND);
    kova_fill(at, byte, n);
    if (!all(at - AROUND, other, AROUND)) wrong(start, n, byte, "wrote before");
    if (!all(at, byte, n)) wrong(start, n, byte, "left a byte");
    if (!all(at + n, other, AROUND)) wrong(start, n, byte, "wrote past");
}

// Ranges that end on a page's last byte with the next page unmapped, and that start on a page's
// first byte with the page before unmapped: a write past either faults. The pages are new to each
// fill, so the first write to each faults inside it.
static void pages(size_t n, uint8_t byte) {
    const size_t page = (size_t)sysconf(_SC_PAGESIZE), inside = (n + 2 * page - 1) / page * page;
    uint8_t *const map = mmap(NULL, inside + 2 * page, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (map == MAP_FAILED || mprotect(map, page, PROT_NONE) != 0 || mprotect(map + page + inside, page, PROT_NONE) != 0) {
        perror("mmap");
        exit(1);
    }
    uint8_t *const lo = map + page, *const hi = lo + inside;
    kova_fill(hi - n, byte, n);
    if (!all(hi - n, byte, n) || !all(lo, 0, inside - n)) wrong(inside - n, n, byte, "to a page's end");
    memset(lo, 0, inside);
    kova_fill(lo, byte, n);
    if (!all(lo, byte, n) || !all(lo + n, 0, inside - n)) wrong(0, n, byte, "from a page's start");
    munmap(map, inside + 2 * page);
}

int main(void) {
    static const uint8_t bytes[] = {0, 0xff, 0x01, 0x80};
    for (size_t b = 0; b < sizeof bytes; b++) {
        for (size_t n = 0; n <= 600; n++) {
            for (size_t start = 0; start < 64; start++) check(start, n, bytes[b]);
            pages(n, bytes[b]);
        }
        static const size_t near[] = {
            1024, 2048, 4096, 8192, 16384, 32768, 65536, 131072, KOVA_FILL_FAST_MIN,
#ifdef KOVA_FILL_FAST_MAX
            KOVA_FILL_FAST_MAX,
#endif
        };
        static const size_t starts[] = {0, 1, 7, 8, 15, 16, 17, 48, 63};
        for (size_t i = 0; i < sizeof near / sizeof *near; i++)
            for (size_t n = near[i] - 65; n <= near[i] + 64; n++) {
                for (size_t s = 0; s < sizeof starts / sizeof *starts; s++) check(starts[s], n, bytes[b]);
                if (n % 13 == 0 || n - near[i] + 1 <= 2) pages(n, bytes[b]);
            }
    }
    if (failures != 0) {
        fprintf(stderr, "fill: %lu failures\n", failures);
        return 1;
    }
    return 0;
}
