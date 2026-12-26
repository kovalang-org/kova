// `kova_move` (`move.h`) against a copy through a buffer of its own: every length 0..300 at every
// start of either range mod 16, apart; every length 0..200 with the destination at each distance
// before and after the source, overlapping or not; 4 KiB; and ranges that end or start at a page
// with no access beside them. Each checks the whole buffer, so a byte written outside the
// destination counts. `system_cc.test.kova`'s test compiles and runs it.
#define _GNU_SOURCE
#include "move.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

#define SIZE 4800
static uint8_t initial[SIZE], buffer[SIZE], want[SIZE], held[SIZE];
static unsigned long failures;

// Move `n` bytes from `buffer + from` to `buffer + to` and check the whole buffer.
static void check(size_t to, size_t from, size_t n, const char *what) {
    memcpy(buffer, initial, SIZE);
    memcpy(want, buffer, SIZE);
    for (size_t i = 0; i < n; i++) held[i] = buffer[from + i];
    for (size_t i = 0; i < n; i++) want[to + i] = held[i];
    kova_move(buffer + to, buffer + from, n);
    if (memcmp(buffer, want, SIZE) == 0) return;
    if (failures++ < 20) fprintf(stderr, "move: %s: %zu bytes from %zu to %zu\n", what, n, from, to);
}

// Ranges that end on a page's last byte with the next page unmapped, and that start on a page's
// first byte with the page before unmapped: a read or write past either faults.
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
    for (size_t n = 0; n <= 300; n++) {
        for (size_t i = 0; i < n; i++) lo[i] = (uint8_t)(i + 1);
        kova_move(hi - n, lo, n);
        if (memcmp(hi - n, lo, n) != 0 && failures++ < 20) fprintf(stderr, "move: %zu bytes to a page's end\n", n);
        for (size_t i = 0; i < n; i++) hi[-1 - (ptrdiff_t)i] = (uint8_t)(i + 7);
        kova_move(lo, hi - n, n);
        if (memcmp(lo, hi - n, n) != 0 && failures++ < 20) fprintf(stderr, "move: %zu bytes from a page's end\n", n);
    }
    for (int m = 0; m < 2; m++) munmap(maps[m], 3 * page);
}

int main(void) {
    for (size_t i = 0; i < SIZE; i++) initial[i] = (uint8_t)(i * 131 + i / 251);
    for (size_t n = 0; n <= 300; n++)
        for (size_t to = 0; to < 16; to++)
            for (size_t from = 0; from < 16; from++) check(1024 + to, 64 + from, n, "apart");
    for (size_t n = 0; n <= 200; n++)
        for (size_t distance = 0; distance <= n + 17; distance++) {
            check(400 + distance, 400, n, "forward overlap");
            check(400, 400 + distance, n, "backward overlap");
        }
    for (size_t s = 0; s < 4; s++) {
        check(16 + s, 4700 - 4096 - s, 4096, "4 KiB, overlapping");
        check(4700 - 4096 - s, 16 + s, 4096, "4 KiB, overlapping the other way");
    }
    pages();
    if (failures != 0) {
        fprintf(stderr, "move: %lu failures\n", failures);
        return 1;
    }
    return 0;
}
