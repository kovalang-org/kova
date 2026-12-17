#include <stdint.h>

static inline const uint16_t *source(void) {
    static const uint16_t value = 7;
    return &value;
}

static inline int16_t read_value(const uint16_t *p) {
    return p ? (int16_t)*p : 0;
}

static inline void take_value(const int16_t *p) {
    (void)p;
}
