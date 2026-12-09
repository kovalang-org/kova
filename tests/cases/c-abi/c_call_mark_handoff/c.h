#include <stdint.h>

static _Thread_local int32_t stamp;
static _Thread_local uint8_t owner_slot;

static inline void set_stamp(int32_t value) { stamp = value; }
static inline int32_t read_stamp(void) { return stamp; }
static inline uint8_t *owner(void) { return &owner_slot; }
