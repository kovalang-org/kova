// `kova_compare` (`compare.h`, its blocks in `arch/<processor>/compare.h`), as `memcmp` and as
// `bcmp`, against a byte loop: every length 0..80 at every start of either range mod 16, equal
// and with one byte unequal at each place, that byte above and below, the bytes after it
// different too; lengths to 300 at two pairs of starts and 4 KiB at four; and ranges that end or start at a
// page with no access beside them. `system_cc.test.kova`'s test compiles and runs it.
#define _GNU_SOURCE
#include "compare_arch.h"
#include "compare.h"

#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <unistd.h>

static unsigned long failures;

static int sign(int x) {
    return (x > 0) - (x < 0);
}

static int reference(const uint8_t *a, const uint8_t *b, size_t n) {
    for (size_t i = 0; i < n; i++)
        if (a[i] != b[i]) return a[i] < b[i] ? -1 : 1;
    return 0;
}

static void check(const uint8_t *a, const uint8_t *b, size_t n, const char *what) {
    const int want = reference(a, b, n);
    const int ordered = kova_compare(a, b, n, 1), equal = kova_compare(a, b, n, 0);
    if (sign(ordered) == want && (equal != 0) == (want != 0)) return;
    if (failures++ < 20)
        fprintf(stderr, "compare: %s: length %zu, starts %zu and %zu mod 16: %d and %d, want %d\n", what, n,
                (size_t)((uintptr_t)a % 16), (size_t)((uintptr_t)b % 16), ordered, equal, want);
}

// Byte pairs that differ: by one, across the sign bit, and as far apart as bytes go.
static const uint8_t pairs[][2] = {{0x00, 0x01}, {0x7f, 0x80}, {0x00, 0xff}, {'a', 'b'}};

// `n` equal bytes at `a` and `b`, then each place unequal in turn, each pair both ways round,
// with the bytes after it unequal the other way, which must not count.
static void each_place(uint8_t *a, uint8_t *b, size_t n) {
    uint8_t same[n + 1];
    for (size_t i = 0; i < n; i++) same[i] = a[i] = b[i] = (uint8_t)(i * 37 + 11);
    check(a, b, n, "equal");
    for (size_t p = 0; p < n; p++) {
        for (size_t k = 0; k < sizeof pairs / sizeof *pairs; k++) {
            for (int swap = 0; swap < 2; swap++) {
                a[p] = pairs[k][swap];
                b[p] = pairs[k][!swap];
                const size_t tail = n - p - 1;
                memset(a + p + 1, b[p], tail);
                memset(b + p + 1, a[p], tail);
                check(a, b, n, "one unequal");
                memcpy(a + p + 1, same + p + 1, tail);
                memcpy(b + p + 1, same + p + 1, tail);
                check(a, b, n, "one unequal, the rest equal");
            }
        }
        a[p] = b[p] = same[p];
    }
}

static void lengths(void) {
    static uint8_t x[4096 + 32], y[4096 + 32];
    const uint8_t *base_x = x + (16 - (uintptr_t)x % 16) % 16, *base_y = y + (16 - (uintptr_t)y % 16) % 16;
    for (size_t n = 0; n <= 80; n++)
        for (size_t oa = 0; oa < 16; oa++)
            for (size_t ob = 0; ob < 16; ob++) each_place((uint8_t *)base_x + oa, (uint8_t *)base_y + ob, n);
    const size_t starts[] = {0, 1, 7, 15};
    for (size_t n = 81; n <= 300; n++)
        for (size_t s = 0; s < 4; s += 2) each_place((uint8_t *)base_x + starts[s], (uint8_t *)base_y + starts[3 - s], n);
    for (size_t s = 0; s < 4; s++) {
        uint8_t *a = (uint8_t *)base_x + starts[s], *b = (uint8_t *)base_y + starts[3 - s];
        for (size_t i = 0; i < 4096; i++) a[i] = b[i] = (uint8_t)i;
        check(a, b, 4096, "4 KiB equal");
        for (size_t p = 0; p < 4096; p += 61) {
            b[p] ^= 0x80;
            check(a, b, 4096, "4 KiB, one unequal");
            b[p] ^= 0x80;
        }
    }
}

// Ranges that end on a page's last byte with the next page unmapped, and that start on a page's
// first byte with the page before unmapped: a read past either faults.
static void pages(void) {
    const size_t page = (size_t)sysconf(_SC_PAGESIZE);
    uint8_t *maps[2];
    for (int m = 0; m < 2; m++) {
        maps[m] = mmap(NULL, 3 * page, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        if (maps[m] == MAP_FAILED || mprotect(maps[m], page, PROT_NONE) != 0 || mprotect(maps[m] + 2 * page, page, PROT_NONE) != 0) {
            perror("mmap");
            exit(1);
        }
    }
    uint8_t *lo = maps[0] + page, *hi = maps[1] + 2 * page;
    for (size_t n = 0; n <= 200; n++) {
        each_place(lo, hi - n, n);
        each_place(hi - n, lo, n);
    }
    for (int m = 0; m < 2; m++) munmap(maps[m], 3 * page);
}

int main(void) {
    lengths();
    pages();
    if (failures != 0) {
        fprintf(stderr, "compare: %lu failures\n", failures);
        return 1;
    }
    return 0;
}
