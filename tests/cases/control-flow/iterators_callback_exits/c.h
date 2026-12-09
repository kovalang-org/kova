#include <stdint.h>

static _Thread_local uint32_t drop_order;
static inline void record_drop(uint32_t id) { drop_order = drop_order * 10 + id; }
static inline uint32_t take_drop_order(void) {
    uint32_t result = drop_order;
    drop_order = 0;
    return result;
}
