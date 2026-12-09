#include <zlib.h>

#include "crc.h"

uint32_t crc8_update(uint32_t crc, uint32_t byte) {
    crc = (crc ^ byte) & 0xff;
    for (int i = 0; i < 8; i++) crc = (crc & 0x80 ? (crc << 1) ^ 0x07 : crc << 1) & 0xff;
    return crc;
}

// Marked for export, as a vendored library's API often is: the library keeps it local all the same.
__attribute__((visibility("default"))) uint32_t crc32_of_word(uint32_t word) {
    const unsigned char bytes[4] = {word & 0xff, (word >> 8) & 0xff, (word >> 16) & 0xff, word >> 24};
    return (uint32_t)crc32(0, bytes, 4);
}
