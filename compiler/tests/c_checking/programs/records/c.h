#include <stdint.h>

union choice {
    int32_t left;
    uint32_t right;
};

struct cell {
    uint16_t count;
    uint8_t tag;
    struct cell *next;
};

typedef struct __attribute__((packed)) packet {
    uint8_t version;
    struct cell cell;
    uint32_t data[2];
    union choice choice;
    unsigned int flag : 3;
} Packet;

struct __attribute__((aligned(32))) aligned_tail {
    uint8_t tag;
    uint16_t value __attribute__((aligned(8)));
    uint32_t tail[];
};

struct held {
    _Bool words[2][3];
    uint32_t (*to_array)[2];
    volatile uint32_t count;
    long double real[2];
    uint32_t *items[2];
    uint16_t **chain;
    uint8_t live;
};

typedef uint8_t Byte;
