#include <stdint.h>
#include <zlib.h>

// zlib's Adler-32 of `n` bytes at `p`, mixed with a constant.
uint32_t mixed_adler(const uint8_t *p, uint32_t n);
