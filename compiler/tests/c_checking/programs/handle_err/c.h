#include <stdint.h>

static inline uint8_t with_number(const uint8_t *p, uint8_t n) { return p ? *p : n; }
static inline uint8_t touch(void *p) { return p ? ++*(uint8_t *)p : 0; }
static inline uint32_t word(uint32_t *p) { return p ? ++*p : 0; }

void note(int32_t label, ...);
