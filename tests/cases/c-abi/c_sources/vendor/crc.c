// A header beside the source, found as C finds it.
#include "crc.h"

uint32_t crc8_update(uint32_t crc, uint32_t byte) {
    crc = (crc ^ byte) & 0xff;
    for (int i = 0; i < 8; i++) crc = crc8_step(crc);
    return crc;
}
