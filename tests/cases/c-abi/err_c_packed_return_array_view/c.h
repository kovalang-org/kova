#include <stdint.h>

struct payload {
    uint32_t words[2];
};

struct __attribute__((packed)) packet {
    uint8_t tag;
    struct payload payload;
};
