// A header by its path from the package's directory, as `c.h` names it.
#include "vendor/crc.h"

uint32_t crc8_step(uint32_t crc) {
    return (crc & 0x80 ? (crc << 1) ^ CRC8_POLY : crc << 1) & 0xff;
}
