#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>

#include "guarded.h"

enum { PAGE = 65536 };

/* Items that start just after an unreadable page, then items that end just before one. */
int main(void) {
    unsigned char *pages = mmap(NULL, 3 * PAGE, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (pages == MAP_FAILED || mprotect(pages, PAGE, PROT_NONE) != 0 || mprotect(pages + 2 * PAGE, PAGE, PROT_NONE) != 0)
        abort();
    int wrong = 0;
    for (size_t n = 0; n < 400; n++) {
        for (int end = 0; end < 2; end++) {
            unsigned char *first = pages + PAGE, *last = pages + 2 * PAGE;
            int32_t *words = (int32_t *)(end ? last - n * sizeof *words : first);
            for (size_t i = 0; i < n; i++) words[i] = 2;
            wrong += guarded_sum(words, n) != (int32_t)(2 * n);
            unsigned char *bytes = end ? last - n : first;
            memset(bytes, 255, n);
            wrong += guarded_wide(bytes, n) != 255 * n;
            double *values = (double *)(end ? last - n * sizeof *values : first);
            for (size_t i = 0; i < n; i++) values[i] = (double)(i % 2);
            wrong += guarded_count(values, n, 0.5) != (n + 1) / 2;
            uint16_t *halves = (uint16_t *)(end ? last - n * sizeof *halves : first);
            for (size_t i = 0; i < n; i++) halves[i] = (uint16_t)i;
            guarded_add(halves, n);
            for (size_t i = 0; i < n; i++) wrong += halves[i] != i + 1;
        }
    }
    printf("wrong: %d\n", wrong);
    return wrong != 0;
}
