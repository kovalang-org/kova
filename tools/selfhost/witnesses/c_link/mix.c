#include "c.h"

uint32_t mixed_adler(const uint8_t *p, uint32_t n) {
    return (uint32_t)adler32(1, p, n) ^ 0x9e3779b9u;
}
