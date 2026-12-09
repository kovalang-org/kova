#include <stddef.h>
#include <stdint.h>

typedef union { uint32_t word; uint8_t bytes[4]; } payload;
typedef struct __attribute__((packed)) {
    uint8_t tag;
    payload data;
} packet;

void fill(packet *out, const uint32_t *seed, const char *label, uint8_t *buf, size_t count);
