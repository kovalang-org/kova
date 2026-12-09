#include <stdint.h>

// CRC-8 of the polynomial x^8 + x^2 + x + 1, one byte at a time.
uint32_t crc8_update(uint32_t crc, uint32_t byte);
// zlib's CRC-32 of the four bytes of `word`, the lowest first.
uint32_t crc32_of_word(uint32_t word);
