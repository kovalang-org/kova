#include <stdint.h>

struct buffers {
    uint8_t left;
    uint8_t right;
    uint8_t bytes[4];
};

static inline uint8_t set(uint8_t *p) { return *p = 3; }
static inline uint8_t pair(uint8_t *a, uint8_t *b, uint8_t n) {
    *a = n;
    return *b = n;
}
static inline uint8_t mix(uint8_t *out, const uint8_t *in) { return *out = *in; }
static inline uint8_t peek_after(const uint8_t *in, uint8_t n) { return *in + n; }
static inline uint8_t put(uint8_t *out, uint8_t n) { return *out = n; }
static inline void choose(const uint8_t *b, uint8_t *out_a, const uint8_t *a, uint8_t *out_b) {
    *out_a = *a;
    *out_b = *b;
}
