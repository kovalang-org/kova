// This package's `helper`, which `other`'s `c.h` defines too.
#include <stdint.h>

int32_t helper(int32_t x) { return x + 1; }

static inline int32_t mine(int32_t x) { return helper(x); }
