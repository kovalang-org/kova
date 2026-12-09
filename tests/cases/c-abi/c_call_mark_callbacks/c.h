#include <stdbool.h>
#include <stdint.h>

static _Thread_local uint8_t bound_slot;
static inline uint8_t *owner_slot(void) { return &bound_slot; }
static inline bool native_ok(void) { return true; }
static inline bool run_native(bool (*check)(void)) { return check(); }
