#define _GNU_SOURCE
#include <stdlib.h>
#include <sys/mman.h>
#include <unistd.h>
#include "c.h"

static uint8_t *pages;
static size_t page_size;

void clear_lanes(uint32_t *narrow, uint64_t *wide) {
    *narrow = 0;
    *wide = 0;
}

uint8_t *lane_window(bool cross) {
    long size = sysconf(_SC_PAGESIZE);
    if (size < 8) abort();
    page_size = (size_t)size;
    pages = mmap(NULL, page_size * 3, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (pages == MAP_FAILED || mprotect(pages + page_size * 2, page_size, PROT_NONE) != 0) abort();
    // Both the 8-byte window and its last 4 bytes straddle the first
    // boundary, or both end exactly at the protected third page.
    return cross ? pages + page_size - 5 : pages + 2 * page_size - 8;
}

void retire_lane_window(void) {
    if (munmap(pages, page_size * 3) != 0) abort();
}
