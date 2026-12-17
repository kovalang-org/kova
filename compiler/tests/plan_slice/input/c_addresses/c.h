#include <stdint.h>

struct __attribute__((packed)) packet {
    uint8_t tag;
    uint32_t count;
};

static inline void set_count(uint32_t *count) { *count = 7; }
static inline void set_tag(struct packet *packet) { packet->tag = 1; }
static inline uint8_t status(const struct packet *packet) {
    return packet->tag == 1 && packet->count == 7 ? 0 : 1;
}
