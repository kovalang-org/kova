#include <stdint.h>

static inline uint32_t twice(uint32_t n) { return n * 2; }
static inline uint32_t apply(uint32_t (*f)(uint32_t), uint32_t n) { return f(n); }
