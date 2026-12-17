#include <stdint.h>

struct buffer { uint8_t bytes[4]; };

static inline uint8_t set(uint8_t *p) { return *p = 3; }
static inline uint8_t consume(const uint8_t *p, uint8_t n) { return *p + n; }
static inline uint8_t mix(uint8_t *out, const uint8_t *in) { return *out = *in; }
static inline uint8_t write_pair(uint8_t *a, uint8_t *b) { return *a = *b = 3; }
