#include <stdint.h>

struct __attribute__((packed)) packet {
    uint8_t tag;
    uint32_t payload;
};
