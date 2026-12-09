#include <stdbool.h>
#include <stdint.h>

// Bit-fields and a `long double`: 32 bytes aligned to 16, as c-abi/c_unions' flagword.
struct flagword {
    unsigned ready : 1;
    unsigned level : 3;
    int32_t count;
    long double weight;
};

// Sets the bit-fields and the weight Kova cannot name; false if `f` is not on its alignment.
bool flagword_fill(struct flagword *f, unsigned level);
// The level, or 99 if `f` is off its alignment or its weight is not 0.5.
unsigned flagword_level(const struct flagword *f);
// Adds one to a byte Kova holds.
void bump(uint8_t *b);
