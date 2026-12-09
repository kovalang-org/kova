#include "adler.h"

uint32_t adler_update(uint32_t sum, uint32_t byte) {
    uint32_t a = sum & 0xffff, b = sum >> 16;
    a = (a + byte) % 65521;
    b = (b + a) % 65521;
    return (b << 16) | a;
}
