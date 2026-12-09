#include <stdint.h>

// Adler-32's two sums, one byte at a time: `a` in the low 16 bits, `b` in the high.
uint32_t adler_update(uint32_t sum, uint32_t byte);
