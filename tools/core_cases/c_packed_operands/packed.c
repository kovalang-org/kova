#include <stdlib.h>
#include "c.h"

#define ALIGNED(p) if ((uintptr_t)(p) % _Alignof(__typeof__(*(p))) != 0) abort()

uint32_t bump(uint32_t *len, uint32_t by) {
    ALIGNED(len);
    uint32_t was = *len;
    *len = was + by;
    return was;
}

void swap_pair(uint32_t *a, uint64_t *b) {
    ALIGNED(a);
    ALIGNED(b);
    uint32_t x = *a;
    *a = (uint32_t)*b;
    *b = x;
}

void add_ten(uint32_t *n) {
    ALIGNED(n);
    *n += 10;
}

uint64_t sum_words(const uint32_t *items, size_t count) {
    uint64_t total = 0;
    for (size_t i = 0; i < count; i++) total += items[i];
    return total;
}

size_t text_length(const char *bytes, size_t count) {
    size_t n = 0;
    while (n < count && bytes[n] != 0) n++;
    return n;
}

void raise_words(uint32_t *items, size_t count) {
    for (size_t i = 0; i < count; i++) items[i] += 1;
}
