#include "../crc.h"

int crc_step(int crc) { return crc + CRC_SEED; }
