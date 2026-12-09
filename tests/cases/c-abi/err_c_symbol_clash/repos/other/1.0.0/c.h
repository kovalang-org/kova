#include <stdint.h>

int32_t helper(int32_t x) { return x * 100; }

static inline int32_t theirs(int32_t x) { return helper(x); }
