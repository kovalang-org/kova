#include <stdint.h>

// The high 64 bits of the 128-bit product of `a` and `b`: `vendor/mulhi.S`.
uint64_t mul_high(uint64_t a, uint64_t b);
