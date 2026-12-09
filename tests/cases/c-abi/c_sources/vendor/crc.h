// CRC-8 of the polynomial x^8 + x^2 + x + 1, one byte at a time.
#include <stdint.h>

#define CRC8_POLY 0x07

uint32_t crc8_update(uint32_t crc, uint32_t byte);
uint32_t crc8_step(uint32_t crc);
