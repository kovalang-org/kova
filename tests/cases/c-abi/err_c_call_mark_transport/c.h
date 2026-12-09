#include <stdint.h>

static inline void touch(uint8_t *p) { if (p) ++*p; }
static inline uint8_t *current(void) { static uint8_t byte; return &byte; }
