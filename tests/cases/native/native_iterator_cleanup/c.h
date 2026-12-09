#include <stdint.h>

static _Thread_local uint32_t drop_order;
static inline void record_drop(uint32_t id) { drop_order = drop_order * 10 + id; }
static inline uint32_t recorded_drops(void) { return drop_order; }
