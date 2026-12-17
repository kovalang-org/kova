#include <stdint.h>

struct work {
    uint8_t tag;
    uint8_t bytes[4];
};

static inline uint8_t set(uint8_t *p) { return *p = 3; }
static inline uint8_t read_byte(const uint8_t *p) { return *p; }
static inline uint8_t set_pair(uint8_t *out, const uint8_t *in) {
    return out && in ? (*out = *in) : 0;
}
