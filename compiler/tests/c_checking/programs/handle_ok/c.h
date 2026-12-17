#include <stdint.h>

static inline uint8_t peek(const uint8_t *p) { return p ? *p : 0; }
static inline uint8_t touch_pair(void *p, const uint8_t *q, uint8_t *out) {
    *out = p ? ++*(uint8_t *)p : 0;
    return q ? *q : *out;
}

void note(int32_t label, ...);
