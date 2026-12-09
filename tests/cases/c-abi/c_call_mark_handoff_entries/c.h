#include <stdint.h>

static _Thread_local int32_t stamp;

static inline void set_stamp(int32_t value) { stamp = value; }
static inline int32_t read_stamp(void) { return stamp; }
static inline int32_t through_c(int32_t (*entry)(int32_t), int32_t value) { return entry(value); }
