#include "c.h"
#include <string.h>

int64_t ints_plain(ints_fn f) {
    return f(200, 1, 2, 3, 4, 5, 6, 7, true, 250, -100, 65000, -30000, 4000000000u, -2000000000,
             9);
}

double mixed_plain(mixed_fn f) {
    return f(1, 2, 3, 4, 5, 6, 7, 8, 0.5, 1.5, 2.5, 3.5, 4.5, 5.5, 6.5, 7.5, 2.25f, 201, 8.5,
             -1234, true, -0.75f, -7);
}

#if defined(__APPLE__)
int64_t ints_dirtied(ints_fn f) { return ints_plain(f); }
double mixed_dirtied(mixed_fn f) { return mixed_plain(f); }
#else
// Each integer and stack argument as the word holding it: the value's bytes, then bytes set
// where the convention leaves them unspecified. Both Linux conventions give every argument
// past the registers a word of its own, in order, so the same words reach the same slots.
#define DIRT 0xa5a5a5a5a5a5a5a5ull
static uint64_t dirty(uint64_t value, int bytes) {
    uint64_t mask = bytes == 8 ? ~0ull : (1ull << (8 * bytes)) - 1;
    return (value & mask) | (DIRT & ~mask);
}
static uint64_t float_word(float x) {
    uint32_t bits;
    memcpy(&bits, &x, 4);
    return dirty(bits, 4);
}

typedef int64_t (*ints_words)(uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t,
                              uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t,
                              uint64_t, uint64_t, uint64_t, uint64_t);
int64_t ints_dirtied(ints_fn f) {
    ints_words g = (ints_words)f;
    return g(dirty(200, 1), 1, 2, 3, 4, 5, 6, 7, dirty(true, 1), dirty(250, 1),
             dirty((uint8_t)-100, 1), dirty(65000, 2), dirty((uint16_t)-30000, 2),
             dirty(4000000000u, 4), dirty((uint32_t)-2000000000, 4), dirty(9, 1));
}

typedef double (*mixed_words)(uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t,
                              uint64_t, uint64_t, double, double, double, double, double,
                              double, double, double, uint64_t, uint64_t, double, uint64_t,
                              uint64_t, uint64_t, uint64_t);
double mixed_dirtied(mixed_fn f) {
    mixed_words g = (mixed_words)f;
    // The double past the registers goes to the stack too, in its place among the words.
    return g(1, 2, 3, 4, 5, 6, 7, 8, 0.5, 1.5, 2.5, 3.5, 4.5, 5.5, 6.5, 7.5, float_word(2.25f),
             dirty(201, 1), 8.5, dirty((uint16_t)-1234, 2), dirty(true, 1), float_word(-0.75f),
             dirty((uint8_t)-7, 1));
}
#endif
