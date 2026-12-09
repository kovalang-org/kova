#include <stdint.h>

struct words {
    uint32_t word;
};

struct __attribute__((packed)) packet {
    uint8_t tag;
    struct words words;
};
