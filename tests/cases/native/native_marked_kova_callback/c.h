#include <stdint.h>
static inline uint32_t probe_value(void) { return 17; }
static inline uint32_t probe_invoke(uint32_t (*f)(uint32_t), uint32_t n) { return f(n); }
