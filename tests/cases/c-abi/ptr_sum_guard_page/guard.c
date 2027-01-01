#define _GNU_SOURCE
#include <stdlib.h>
#include <sys/mman.h>
#include <unistd.h>
#include "c.h"

static uint8_t *pages;
static size_t page_size;

uint8_t *at_guard_page(void) {
    long size = sysconf(_SC_PAGESIZE);
    if (size < 2) abort();
    page_size = (size_t)size;
    pages = mmap(NULL, page_size * 2, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (pages == MAP_FAILED || mprotect(pages + page_size, page_size, PROT_NONE) != 0) abort();
    pages[page_size - 2] = 'A';
    pages[page_size - 1] = 0;
    return pages + page_size - 2;
}

void retire_guard_page(void) {
    if (munmap(pages, page_size * 2) != 0) abort();
}
